import SwiftUI

/// Throwaway prototype of the dictation UI (issue #148). Nothing here listens to a microphone:
/// a scripted fake plays the states the decisions of #146, #147 and #149 describe.
///
/// Launch with `--dictation-prototype`, optionally `--dictation-state=<state>` to start frozen in
/// a state: idle, preparing, listening, expanded, denied, unsupported, failed.
enum DictationPrototypeLaunch {
    /// Throwaway branch: the prototype is what the app shows, so a Tuist Preview opens on it. Pass
    /// `--real-app` to get the normal app back.
    static var isRequested: Bool { !CommandLine.arguments.contains("--real-app") }

    static var initialState: String? {
        CommandLine.arguments.first { $0.hasPrefix("--dictation-state=") }
            .map { String($0.dropFirst("--dictation-state=".count)) }
    }
}

enum DictationNotice: Hashable {
    case microphoneDenied
    case unsupported(language: String)
    case downloadFailed
}

struct DictationPrototypeView: View {
    @State private var phase: DictationPhase = .idle
    @State private var notice: DictationNotice?
    @State private var draft = ""
    @State private var modelReady = false
    @State private var failNext: DictationNotice?
    @State private var task: Task<Void, Never>?
    @FocusState private var focused: Bool

    private static let sentence =
        "Bonjour, ceci est un test de dictée vocale en français, pour voir le texte arriver en direct dans le composer."

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Dictation prototype").font(.headline)
                Text("Tap the mic. The first tap downloads the model (fake), the second listens. Pick a failure to make the next tap fail.")
                    .font(.footnote).foregroundStyle(.secondary)
                Picker("Next tap fails with", selection: $failNext) {
                    Text("Nothing").tag(DictationNotice?.none)
                    Text("Mic denied").tag(DictationNotice?.some(.microphoneDenied))
                    Text("Unsupported").tag(DictationNotice?.some(.unsupported(language: "French")))
                    Text("Download failed").tag(DictationNotice?.some(.downloadFailed))
                }
                .pickerStyle(.menu)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer()

            VStack(spacing: 8) {
                if let notice { noticeView(notice) }
                ChatComposer(
                    draft: $draft,
                    isFocused: $focused,
                    onAdd: {},
                    canSend: !draft.isEmpty,
                    onSend: { draft = "" },
                    dictation: phase,
                    onDictationTap: tap
                )
            }
        }
        .onAppear(perform: applyLaunchState)
    }

    @ViewBuilder private func noticeView(_ notice: DictationNotice) -> some View {
        ComposerStatus {
            switch notice {
            case .microphoneDenied:
                Text("Allow the microphone in Settings to dictate.")
                Button("Open Settings") { self.notice = nil }
            case let .unsupported(language):
                Text("Dictation in \(language) isn't available on this device.")
            case .downloadFailed:
                Text("Couldn't download the model.")
                Button("Retry") { tap() }
            }
        }
    }

    private func tap() {
        notice = nil
        switch phase {
        case .listening:
            task?.cancel()
            phase = .idle
        case .preparing:
            task?.cancel()
            phase = .idle
        case .idle:
            if let failure = failNext, failure == .microphoneDenied || failure == .unsupported(language: "French") {
                notice = failure
            } else if !modelReady {
                prepare()
            } else {
                listen()
            }
        }
    }

    private func prepare() {
        phase = .preparing(progress: 0)
        task = Task { @MainActor in
            for step in 1 ... 30 {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
                phase = .preparing(progress: Double(step) / 30)
                if failNext == .downloadFailed, step == 14 {
                    phase = .idle
                    notice = .downloadFailed
                    failNext = nil
                    return
                }
            }
            modelReady = true
            phase = .idle
        }
    }

    private func listen() {
        phase = .listening
        let words = Self.sentence.split(separator: " ").map(String.init)
        task = Task { @MainActor in
            var text = ""
            for word in words {
                try? await Task.sleep(for: .milliseconds(380))
                if Task.isCancelled { return }
                text += (text.isEmpty ? "" : " ") + word
                draft = text
            }
            phase = .idle
        }
    }

    private func applyLaunchState() {
        guard let state = DictationPrototypeLaunch.initialState else { return }
        switch state {
        case "preparing": phase = .preparing(progress: 0.6)
        case "listening":
            phase = .listening
            draft = "Bonjour, ceci est un test"
        case "expanded":
            phase = .listening
            draft = Self.sentence
        case "denied": notice = .microphoneDenied
        case "unsupported": notice = .unsupported(language: "French")
        case "failed": notice = .downloadFailed
        default: break
        }
    }
}
