import HermesAPI
import HermesChat
import SwiftUI

/// The approval card of a transcript: the redacted command Hermes holds, what the agent wants, and the
/// choices Hermes offers for it. Allow and Deny are buttons; "for this session" and "always" are in a menu,
/// and "always" asks to confirm. A choice the entry does not offer is not shown. Once the approval is over it
/// folds into a one-line row. No countdown: the card turns expired when the sidecar says so.
///
/// Same card on iPhone, iPad and Mac (ADR 0001): it only shows on a reply that has approvals.
struct ApprovalCardView: View {
    let entry: ApprovalEntry
    let onAnswer: (ApprovalChoice) -> Void

    @State private var showsFullCommand = false
    @State private var confirmsAlways = false

    private var approval: Approval { entry.approval }

    private var isLongCommand: Bool {
        approval.command.count > 120 || approval.command.split(separator: "\n").count > 3
    }

    var body: some View {
        if case .resolved(let resolution) = entry.state {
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
            if let description = approval.description {
                Text(description).font(.subheadline)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(approval.command)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(showsFullCommand ? nil : 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(.black.opacity(0.25), in: .rect(cornerRadius: 10))
                    .accessibilityLabel("Command: \(approval.command)")
                if isLongCommand {
                    Button(showsFullCommand ? "Show less" : "Show full command") {
                        showsFullCommand.toggle()
                    }
                    .font(.footnote)
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }
            if entry.state == .failed {
                Label("Your answer was not sent. Try again.", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.red)
            }
            actions
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.orange.opacity(0.35)))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .confirmationDialog(
            "Always allow this command?", isPresented: $confirmsAlways, titleVisibility: .visible
        ) {
            Button("Always allow", role: .destructive) { onAnswer(.always) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will be allowed in every conversation from now on. This can only be undone by editing the instance's config.yaml.")
        }
        .sensoryFeedback(.warning, trigger: entry.id)
    }

    @ViewBuilder
    private var actions: some View {
        if case .sending = entry.state {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Sending your answer…").font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 10) {
                if approval.choices.contains(.deny) {
                    Button { onAnswer(.deny) } label: {
                        Text("Deny").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .accessibilityLabel("Deny this command")
                }
                if approval.choices.contains(.once) {
                    Button { onAnswer(.once) } label: {
                        Text(entry.state == .failed ? "Try again" : "Allow").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel(entry.state == .failed ? "Try again: allow this command once" : "Allow this command once")
                }
                if approval.choices.contains(.session) || approval.choices.contains(.always) {
                    Menu {
                        if approval.choices.contains(.session) {
                            Button("Allow for this session") { onAnswer(.session) }
                        }
                        if approval.choices.contains(.always) {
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
            case .allowed(.some(.session)): ("checkmark.shield", .green, "Allowed for this session")
            case .allowed(.some(.always)): ("checkmark.shield", .green, "Always allowed")
            case .allowed(.some(.once)): ("checkmark.shield", .green, "Allowed once")
            case .allowed: ("checkmark.shield", .green, "Allowed")
            case .denied: ("xmark.shield", .red, "Denied")
            case .expired: ("clock.badge.xmark", .secondary, "Expired: no answer in time")
            case .elsewhere: ("person.2", .secondary, "Already answered on another device")
            case .interrupted: ("stop.circle", .secondary, "Interrupted by your message")
            }
        return VStack(alignment: .leading, spacing: 4) {
            Label(text, systemImage: icon)
                .font(.footnote.weight(.medium))
                .foregroundStyle(color)
            Text(approval.command)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(color.opacity(0.6)).frame(width: 2) }
        .accessibilityElement(children: .combine)
        .sensoryFeedback(.success, trigger: resolution)
    }
}
