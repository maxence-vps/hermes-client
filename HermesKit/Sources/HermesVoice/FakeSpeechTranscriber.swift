import Foundation

/// A transcriber that replays a script, for tests and previews. It never touches a microphone.
public actor FakeSpeechTranscriber: SpeechTranscribing {
    /// What the fake does.
    public struct Script: Sendable {
        public var supported: [Locale]
        public var installed: [Locale]
        /// Progress values `prepare` yields. Empty means nothing to download.
        public var preparationProgress: [Double]
        /// Makes `prepare` fail after its progress values.
        public var preparationError: DictationError?
        /// Makes `prepare` yield its progress and then wait for ever, until cancelled.
        public var preparationHangs: Bool
        /// The updates `start` yields, in order.
        public var updates: [TranscriptionUpdate]
        /// Makes `start` fail after its updates.
        public var listeningError: DictationError?
        /// Delivered by `stop()` just before the stream finishes: the last text of a real recognizer.
        public var finalOnStop: String?
        /// Finishes the stream by itself after the updates, as when the speaker is silent for long.
        public var endsAfterUpdates: Bool
        /// Pause before each progress value and update. Zero for tests.
        public var delay: Duration

        public init(
            supported: [Locale] = [Locale(identifier: "en_US"), Locale(identifier: "fr_FR")],
            installed: [Locale] = [Locale(identifier: "en_US")],
            preparationProgress: [Double] = [],
            preparationError: DictationError? = nil,
            preparationHangs: Bool = false,
            updates: [TranscriptionUpdate] = [],
            listeningError: DictationError? = nil,
            finalOnStop: String? = nil,
            endsAfterUpdates: Bool = false,
            delay: Duration = .zero
        ) {
            self.supported = supported
            self.installed = installed
            self.preparationProgress = preparationProgress
            self.preparationError = preparationError
            self.preparationHangs = preparationHangs
            self.updates = updates
            self.listeningError = listeningError
            self.finalOnStop = finalOnStop
            self.endsAfterUpdates = endsAfterUpdates
            self.delay = delay
        }
    }

    /// What was asked of the fake, in order.
    public enum Call: Equatable, Sendable {
        case prepare(String)
        case start(String)
        case stop
    }

    public var script: Script
    public private(set) var calls: [Call] = []
    /// `true` once the stream of a `prepare` ended, however it ended.
    public private(set) var preparationEnded = false
    /// `true` once the stream of a `start` ended, however it ended.
    public private(set) var listeningEnded = false

    private var listening: AsyncThrowingStream<TranscriptionUpdate, any Error>.Continuation?

    public init(script: Script = Script()) {
        self.script = script
    }

    public func setScript(_ script: Script) {
        self.script = script
    }

    public func supportedLocales() async -> [Locale] { script.supported }

    public func installedLocales() async -> [Locale] { script.installed }

    public func prepare(locale: Locale) async -> AsyncThrowingStream<Double, any Error> {
        calls.append(.prepare(VoiceLocale.normalizedIdentifier(locale.identifier)))
        let script = script
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Double.self, throwing: (any Error).self)
        let work = Task {
            for progress in script.preparationProgress {
                if script.delay != .zero { try? await Task.sleep(for: script.delay) }
                continuation.yield(progress)
            }
            if script.preparationHangs { return }
            if let error = script.preparationError {
                continuation.finish(throwing: error)
            } else {
                continuation.finish()
            }
        }
        continuation.onTermination = { _ in
            work.cancel()
            Task { await self.markPreparationEnded() }
        }
        return stream
    }

    public func start(locale: Locale) async -> AsyncThrowingStream<TranscriptionUpdate, any Error> {
        calls.append(.start(VoiceLocale.normalizedIdentifier(locale.identifier)))
        let script = script
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: TranscriptionUpdate.self, throwing: (any Error).self)
        listening = continuation
        let work = Task {
            for update in script.updates {
                if script.delay != .zero { try? await Task.sleep(for: script.delay) }
                continuation.yield(update)
            }
            if let error = script.listeningError {
                continuation.finish(throwing: error)
            } else if script.endsAfterUpdates {
                continuation.finish()
            }
        }
        continuation.onTermination = { _ in
            work.cancel()
            Task { await self.markListeningEnded() }
        }
        return stream
    }

    public func stop() async {
        calls.append(.stop)
        guard let listening else { return }
        self.listening = nil
        if let last = script.finalOnStop { listening.yield(.final(last)) }
        listening.finish()
    }

    private func markPreparationEnded() { preparationEnded = true }

    private func markListeningEnded() { listeningEnded = true }
}
