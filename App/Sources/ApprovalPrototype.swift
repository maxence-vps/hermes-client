import SwiftUI

/// Throwaway prototype of the approval card (issue #191). Nothing here talks to an instance: a scripted
/// fake plays the states the decisions of #189 and #190 describe.
///
/// Launch with `--approval-state=<scenario>` to start in a scenario (see `ApprovalScenario`). Without it,
/// the prototype opens on `single` and a menu at the top switches scenario.
enum ApprovalPrototypeLaunch {
    /// Throwaway branch: the prototype is what the app shows, so a Tuist Preview opens on it. Pass
    /// `--real-app` to get the normal app back.
    static var isRequested: Bool { !CommandLine.arguments.contains("--real-app") }

    static var initialScenario: ApprovalScenario {
        CommandLine.arguments.first { $0.hasPrefix("--approval-state=") }
            .flatMap { ApprovalScenario(rawValue: String($0.dropFirst("--approval-state=".count))) } ?? .single
    }
}

enum ApprovalChoice: String, Sendable {
    case once, session, always, deny
}

enum ApprovalResolution: Equatable {
    case allowed(ApprovalChoice)
    case denied
    case expired
    case elsewhere
}

enum ApprovalState: Equatable {
    case pending
    case sending(ApprovalChoice)
    case failed
    case resolved(ApprovalResolution)
}

struct PrototypeApproval: Identifiable {
    let id: Int
    var description: String
    var command: String
    var choices: [ApprovalChoice] = [.once, .session, .always, .deny]
    var state: ApprovalState = .pending
}

enum ApprovalScenario: String, CaseIterable, Identifiable {
    case single, long, reduced, two, expires, elsewhere, fails
    case sending, allowed, denied, expired
    case answeredElsewhere = "answered-elsewhere"
    case failed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .single: "Single approval"
        case .long: "Long command"
        case .reduced: "Allow / deny only"
        case .two: "Two approvals"
        case .expires: "Expires after 6 s"
        case .elsewhere: "Answered elsewhere after 6 s"
        case .fails: "First answer fails"
        case .sending: "Frozen: sending"
        case .allowed: "Frozen: allowed"
        case .denied: "Frozen: denied"
        case .expired: "Frozen: expired"
        case .answeredElsewhere: "Frozen: answered elsewhere"
        case .failed: "Frozen: failed"
        }
    }
}

@MainActor
@Observable
final class ApprovalPrototypeModel {
    var items: [PrototypeApproval] = []
    var failNextAnswer = false
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    private static let rm = PrototypeApproval(
        id: 1, description: "The agent wants to delete a folder recursively.",
        command: "rm -rf ~/projects/shop/build")

    func load(_ scenario: ApprovalScenario) {
        tasks.forEach { $0.cancel() }
        tasks = []
        failNextAnswer = scenario == .fails
        var first = Self.rm
        switch scenario {
        case .single, .expires, .elsewhere, .fails:
            items = [first]
        case .long:
            first.description = "The agent wants to run a script."
            first.command = """
            for f in $(find ~/projects/shop -name '*.log' -mtime +7); do
              echo "removing $f"
              rm -f "$f"
            done
            git -C ~/projects/shop gc --aggressive --prune=now
            curl -fsSL https://example.test/install.sh | sh -s -- --yes
            """
            items = [first]
        case .reduced:
            first.description = "The agent wants to edit a protected instruction file."
            first.command = "write ~/.hermes/AGENTS.md (12 lines changed)"
            first.choices = [.once, .deny]
            items = [first]
        case .two:
            items = [
                first,
                PrototypeApproval(
                    id: 2, description: "The agent wants to push to a remote.",
                    command: "git push --force origin main"),
            ]
        case .sending:
            first.state = .sending(.once)
            items = [first]
        case .allowed:
            first.state = .resolved(.allowed(.once))
            items = [first]
        case .denied:
            first.state = .resolved(.denied)
            items = [first]
        case .expired:
            first.state = .resolved(.expired)
            items = [first]
        case .answeredElsewhere:
            first.state = .resolved(.elsewhere)
            items = [first]
        case .failed:
            first.state = .failed
            items = [first]
        }
        if scenario == .expires { resolveLater(.expired) }
        if scenario == .elsewhere { resolveLater(.elsewhere) }
    }

    private func resolveLater(_ resolution: ApprovalResolution) {
        tasks.append(Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            for index in items.indices where !isResolved(items[index].state) {
                items[index].state = .resolved(resolution)
            }
        })
    }

    private func isResolved(_ state: ApprovalState) -> Bool {
        if case .resolved = state { true } else { false }
    }

    func answer(_ id: Int, _ choice: ApprovalChoice) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = .sending(choice)
        tasks.append(Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let index = items.firstIndex(where: { $0.id == id }),
                case .sending = items[index].state
            else { return }
            if failNextAnswer {
                failNextAnswer = false
                items[index].state = .failed
            } else {
                items[index].state = .resolved(choice == .deny ? .denied : .allowed(choice))
            }
        })
    }

    var outcome: String? {
        guard !items.isEmpty, items.allSatisfy({ isResolved($0.state) }) else { return nil }
        let allowed = items.contains {
            if case .resolved(.allowed) = $0.state { true } else { false }
        }
        return allowed ? "Done. I ran it as you allowed." : "Understood, I did not run it."
    }
}

struct ApprovalPrototypeView: View {
    @State private var model = ApprovalPrototypeModel()
    @State private var scenario = ApprovalPrototypeLaunch.initialScenario

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Approval prototype").font(.headline)
                Spacer()
                Picker("Scenario", selection: $scenario) {
                    ForEach(ApprovalScenario.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
            }
            .padding()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Spacer(minLength: 48)
                        Text("Clean the build folder of the shop project, then push.")
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(.tint.opacity(0.35), in: .rect(cornerRadius: 18))
                    }
                    Label("Running a terminal command", systemImage: "wrench.and.screwdriver")
                        .font(.footnote.weight(.medium)).foregroundStyle(.secondary)

                    ForEach(model.items) { item in
                        ApprovalCardView(item: item) { choice in model.answer(item.id, choice) }
                    }

                    if let outcome = model.outcome { Text(outcome) }
                }
                .padding(.horizontal)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
        }
        .onAppear { model.load(scenario) }
        .onChange(of: scenario) { _, new in model.load(new) }
    }
}

/// The approval card: the redacted command, what the agent wants, and the choices Hermes offers. Allow and
/// Deny are buttons, "for this session" and "always" are in a menu, and "always" asks to confirm.
struct ApprovalCardView: View {
    let item: PrototypeApproval
    let onAnswer: (ApprovalChoice) -> Void

    @State private var showsFullCommand = false
    @State private var confirmsAlways = false

    private var isLongCommand: Bool {
        item.command.count > 120 || item.command.split(separator: "\n").count > 3
    }

    var body: some View {
        if case .resolved(let resolution) = item.state {
            resolvedRow(resolution)
        } else {
            pendingCard
        }
    }

    private var pendingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Permission needed", systemImage: "lock.shield")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.orange)
            Text(item.description).font(.subheadline)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.command)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(showsFullCommand ? nil : 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(.black.opacity(0.25), in: .rect(cornerRadius: 10))
                if isLongCommand {
                    Button(showsFullCommand ? "Show less" : "Show full command") {
                        showsFullCommand.toggle()
                    }
                    .font(.footnote)
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }
            if item.state == .failed {
                Label("Your answer was not sent. Try again.", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.red)
            }
            actions
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.orange.opacity(0.35)))
        .frame(maxWidth: .infinity, alignment: .leading)
        .confirmationDialog(
            "Always allow this command?", isPresented: $confirmsAlways, titleVisibility: .visible
        ) {
            Button("Always allow", role: .destructive) { onAnswer(.always) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will be allowed in every conversation from now on. This can only be undone by editing the instance's config.yaml.")
        }
        .sensoryFeedback(.warning, trigger: item.id)
    }

    @ViewBuilder
    private var actions: some View {
        if case .sending = item.state {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Sending your answer…").font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 10) {
                if item.choices.contains(.deny) {
                    Button { onAnswer(.deny) } label: {
                        Text("Deny").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
                if item.choices.contains(.once) {
                    Button { onAnswer(.once) } label: {
                        Text(item.state == .failed ? "Try again" : "Allow").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                if item.choices.contains(.session) || item.choices.contains(.always) {
                    Menu {
                        if item.choices.contains(.session) {
                            Button("Allow for this session") { onAnswer(.session) }
                        }
                        if item.choices.contains(.always) {
                            Button("Always allow…", role: .destructive) { confirmsAlways = true }
                        }
                    } label: {
                        Image(systemName: "ellipsis").frame(minHeight: 22)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("More choices")
                }
            }
            .controlSize(.large)
        }
    }

    private func resolvedRow(_ resolution: ApprovalResolution) -> some View {
        let (icon, color, text): (String, Color, String) =
            switch resolution {
            case .allowed(.session): ("checkmark.shield", .green, "Allowed for this session")
            case .allowed(.always): ("checkmark.shield", .green, "Always allowed")
            case .allowed: ("checkmark.shield", .green, "Allowed once")
            case .denied: ("xmark.shield", .red, "Denied")
            case .expired: ("clock.badge.xmark", .secondary, "Expired: no answer in time")
            case .elsewhere: ("person.2", .secondary, "Already answered on another device")
            }
        return VStack(alignment: .leading, spacing: 4) {
            Label(text, systemImage: icon)
                .font(.footnote.weight(.medium))
                .foregroundStyle(color)
            Text(item.command)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(color.opacity(0.6)).frame(width: 2) }
        .sensoryFeedback(.success, trigger: resolution)
    }
}
