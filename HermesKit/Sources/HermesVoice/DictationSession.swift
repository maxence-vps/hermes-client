import Foundation

#if !os(Linux)
    import Observation
#endif

/// The state of a dictation, as the composer shows it, and the text dictated so far.
///
/// One tap drives it (`tap(locale:)`): from idle it prepares the transcriber (permission, then the model)
/// and listens; while preparing it cancels; while listening it stops. When a model had to be downloaded
/// the session goes back to idle with the model ready instead of listening, because the user was waiting
/// for a progress bar, not talking: the next tap listens.
///
/// `@Observable` is applied on Apple platforms, see `RemoteSessionList` for why it is left out on Linux.
@MainActor
#if !os(Linux)
    @Observable
#endif
public final class DictationSession {
    public enum State: Equatable, Sendable {
        case idle
        /// Getting the permission and the model. `progress` is 0 to 1 while a model downloads.
        case preparing(progress: Double)
        case listening
        case failed(DictationError)
    }

    public private(set) var state: State = .idle
    /// What was dictated since the listening began: the final phrases, then the one being spoken.
    public private(set) var text = ""

    private let transcriber: any SpeechTranscribing
    private var committed = ""
    private var volatile = ""
    private var readyLocales: Set<String> = []
    private var task: Task<Void, Never>?
    /// Bumped whenever a run is cancelled or replaced, so a run that is winding down changes nothing.
    private var generation = 0

    public init(transcriber: any SpeechTranscribing) {
        self.transcriber = transcriber
    }

    /// `true` while a tap would stop or cancel something.
    public var isBusy: Bool {
        switch state {
        case .preparing, .listening: true
        case .idle, .failed: false
        }
    }

    /// The tap on the mic button.
    public func tap(locale: Locale) {
        switch state {
        case .idle, .failed:
            begin(locale: locale)
        case .preparing:
            cancel()
        case .listening:
            Task { await stop() }
        }
    }

    /// Ends the listening. The last text comes out and the state goes back to idle once the transcriber
    /// has delivered it.
    public func stop() async {
        guard state == .listening else { return }
        await transcriber.stop()
    }

    /// Gives up on the preparation or the listening at once, keeping the text dictated so far.
    public func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        if isBusy {
            commitVolatile()
            state = .idle
        }
    }

    /// Clears the failure, if any.
    public func dismissFailure() {
        if case .failed = state { state = .idle }
    }

    /// Forgets the dictated text, for example once the message was sent.
    public func clearText() {
        committed = ""
        volatile = ""
        text = ""
    }

    private func begin(locale: Locale) {
        generation += 1
        let run = generation
        state = .preparing(progress: 0)
        task = Task { [weak self] in
            await self?.run(locale: locale, run: run)
        }
    }

    private func run(locale: Locale, run: Int) async {
        let id = VoiceLocale.normalizedIdentifier(locale.identifier)
        do {
            if !readyLocales.contains(id) {
                var downloaded = false
                for try await progress in await transcriber.prepare(locale: locale) {
                    guard run == generation else { return }
                    downloaded = true
                    state = .preparing(progress: min(max(progress, 0), 1))
                }
                guard run == generation else { return }
                readyLocales.insert(id)
                if downloaded {
                    state = .idle
                    return
                }
            }
            clearText()
            state = .listening
            for try await update in await transcriber.start(locale: locale) {
                guard run == generation else { return }
                apply(update)
            }
            guard run == generation else { return }
            commitVolatile()
            state = .idle
        } catch {
            guard run == generation else { return }
            commitVolatile()
            state = .failed(DictationError(error))
        }
    }

    private func apply(_ update: TranscriptionUpdate) {
        switch update {
        case let .volatile(phrase):
            volatile = phrase
        case let .final(phrase):
            committed = Self.join(committed, phrase)
            volatile = ""
        }
        text = Self.join(committed, volatile)
    }

    /// A phrase still provisional when the listening ends is kept as it is.
    private func commitVolatile() {
        guard !volatile.isEmpty else { return }
        committed = Self.join(committed, volatile)
        volatile = ""
        text = committed
    }

    private static func join(_ head: String, _ tail: String) -> String {
        let tail = tail.trimmingCharacters(in: .whitespaces)
        if head.isEmpty { return tail }
        if tail.isEmpty { return head }
        return head + " " + tail
    }
}
