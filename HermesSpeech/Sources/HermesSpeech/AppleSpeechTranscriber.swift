#if canImport(Speech)
    import AVFoundation
    import Foundation
    import HermesVoice
    import Speech

    /// Dictation with Apple's on-device speech models: `SpeechTranscriber` (or `DictationTranscriber` for a
    /// language the first one does not handle), `AssetInventory` for the models, and the microphone through
    /// an `AVAudioEngine` this type owns. Nothing leaves the device.
    ///
    /// The decisions that need no speech framework (which recognizer, error mapping) are in
    /// `SpeechChoices.swift` and tested everywhere; the rest only runs where speech recognition exists, so it
    /// is checked on a device (see the open points of the research note, issue 145).
    public actor AppleSpeechTranscriber: SpeechTranscribing {
        /// What is running between `start` and the end of its stream.
        private struct Listening {
            let engine: AVAudioEngine
            let analyzer: SpeechAnalyzer
            let input: AsyncStream<AnalyzerInput>.Continuation
            let results: Task<Void, Never>
        }

        private var listening: Listening?

        public init() {}

        // MARK: Locales

        public func supportedLocales() async -> [Locale] {
            var locales = await SpeechTranscriber.supportedLocales
            for locale in await DictationTranscriber.supportedLocales
            where !locales.contains(where: { VoiceLocale.matches($0, locale) }) {
                locales.append(locale)
            }
            return locales
        }

        public func installedLocales() async -> [Locale] {
            var locales = await SpeechTranscriber.installedLocales
            for locale in await DictationTranscriber.installedLocales
            where !locales.contains(where: { VoiceLocale.matches($0, locale) }) {
                locales.append(locale)
            }
            return locales
        }

        // MARK: Preparation

        public func prepare(locale: Locale) async -> AsyncThrowingStream<Double, any Error> {
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: Double.self, throwing: (any Error).self)
            let work = Task {
                do {
                    try await MicrophoneAccess.require()
                    let recognizer = try await Recognizer.make(for: locale)
                    try await Self.install(recognizer, progress: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
            return stream
        }

        /// Downloads the model of `recognizer` if it is not on the device, yielding the progress.
        private static func install(
            _ recognizer: Recognizer, progress: AsyncThrowingStream<Double, any Error>.Continuation
        ) async throws {
            let request: AssetInstallationRequest?
            do {
                request = try await AssetInventory.assetInstallationRequest(supporting: recognizer.modules)
            } catch {
                throw SpeechErrorMapping.downloadError(error)
            }
            guard let request else { return }
            let fraction = request.progress
            let poller = Task {
                while !Task.isCancelled {
                    progress.yield(fraction.fractionCompleted)
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            defer { poller.cancel() }
            do {
                try await request.downloadAndInstall()
            } catch {
                throw SpeechErrorMapping.downloadError(error)
            }
            progress.yield(1)
        }

        // MARK: Listening

        public func start(locale: Locale) async -> AsyncThrowingStream<TranscriptionUpdate, any Error> {
            await endListening()
            let (stream, continuation) = AsyncThrowingStream.makeStream(
                of: TranscriptionUpdate.self, throwing: (any Error).self)
            do {
                try await MicrophoneAccess.require()
                let recognizer = try await Recognizer.make(for: locale)
                let analyzer = SpeechAnalyzer(modules: recognizer.modules)
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: recognizer.modules)
                let (inputs, input) = AsyncStream.makeStream(of: AnalyzerInput.self)

                let results = Task {
                    do {
                        for try await update in recognizer.updates() { continuation.yield(update) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: SpeechErrorMapping.listeningError(error))
                    }
                }
                let engine = try Self.openMicrophone(feeding: input, format: format)
                listening = Listening(engine: engine, analyzer: analyzer, input: input, results: results)
                try await analyzer.start(inputSequence: inputs)
            } catch {
                await endListening()
                continuation.finish(throwing: SpeechErrorMapping.listeningError(error))
                return stream
            }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.endListening() }
            }
            return stream
        }

        public func stop() async {
            guard let running = listening else { return }
            listening = nil
            Self.closeMicrophone(running.engine)
            running.input.finish()
            // Lets the recognizer deliver what it still holds; the results stream then ends by itself.
            try? await running.analyzer.finalizeAndFinishThroughEndOfInput()
            await running.results.value
        }

        /// Stops everything at once, without waiting for the last text.
        private func endListening() async {
            guard let running = listening else { return }
            listening = nil
            Self.closeMicrophone(running.engine)
            running.input.finish()
            running.results.cancel()
            await running.analyzer.cancelAndFinishNow()
        }

        // MARK: Microphone

        /// Opens the microphone and feeds the analyzer with its buffers converted to `format`.
        private static func openMicrophone(
            feeding input: AsyncStream<AnalyzerInput>.Continuation, format: AVAudioFormat?
        ) throws -> AVAudioEngine {
            #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .measurement)
                try session.setActive(true)
            #endif
            let engine = AVAudioEngine()
            let node = engine.inputNode
            let microphoneFormat = node.outputFormat(forBus: 0)
            let converter = BufferConverter(from: microphoneFormat, to: format ?? microphoneFormat)
            node.installTap(onBus: 0, bufferSize: 4096, format: microphoneFormat) { buffer, _ in
                if let converted = converter.convert(buffer) {
                    input.yield(AnalyzerInput(buffer: converted))
                }
            }
            engine.prepare()
            try engine.start()
            return engine
        }

        private static func closeMicrophone(_ engine: AVAudioEngine) {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            #if os(iOS)
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }

    /// The recognizer picked for a language, behind one shape.
    private enum Recognizer {
        case speech(SpeechTranscriber)
        case dictation(DictationTranscriber)

        static func make(for locale: Locale) async throws -> Recognizer {
            let choice = RecognizerChoice.choose(
                for: locale,
                speechAvailable: SpeechTranscriber.isAvailable,
                speechSupported: await SpeechTranscriber.supportedLocales,
                dictationSupported: await DictationTranscriber.supportedLocales)
            switch choice {
            case .speech:
                // `fastResults` is what makes the provisional text come while the user speaks: without it
                // the recognizer holds every volatile result back until the audio stops (measured on a Mac
                // with live-paced audio: all of it at once after 12 s, against about 1 s behind with it).
                return .speech(
                    SpeechTranscriber(
                        locale: locale, transcriptionOptions: [],
                        reportingOptions: [.volatileResults, .fastResults],
                        attributeOptions: []))
            case .dictation:
                return .dictation(
                    DictationTranscriber(
                        locale: locale, contentHints: [], transcriptionOptions: [],
                        reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: []))
            case .unsupported:
                throw DictationError.unsupportedLanguage(VoiceLocale.normalizedIdentifier(locale.identifier))
            }
        }

        var modules: [any SpeechModule] {
            switch self {
            case let .speech(transcriber): [transcriber]
            case let .dictation(transcriber): [transcriber]
            }
        }

        /// The results of the recognizer as dictation updates.
        func updates() -> AsyncThrowingStream<TranscriptionUpdate, any Error> {
            let (stream, continuation) = AsyncThrowingStream.makeStream(
                of: TranscriptionUpdate.self, throwing: (any Error).self)
            let work = Task {
                do {
                    switch self {
                    case let .speech(transcriber):
                        for try await result in transcriber.results {
                            continuation.yield(TranscriptionUpdate(text: String(result.text.characters), isFinal: result.isFinal))
                        }
                    case let .dictation(transcriber):
                        for try await result in transcriber.results {
                            continuation.yield(TranscriptionUpdate(text: String(result.text.characters), isFinal: result.isFinal))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
            return stream
        }
    }

    /// The microphone permission, asked on the first dictation.
    enum MicrophoneAccess {
        static var authorization: MicrophoneAuthorization {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .notDetermined: .notDetermined
            case .restricted: .restricted
            case .denied: .denied
            case .authorized: .authorized
            @unknown default: .denied
            }
        }

        /// Asks for the permission if needed and throws `microphoneDenied` or `microphoneRestricted` when
        /// the microphone cannot be used.
        static func require() async throws {
            if let error = authorization.blockingError { throw error }
            if authorization == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            if let error = authorization.blockingError { throw error }
        }
    }

    /// Converts the microphone buffers to the format the analyzer wants. Used from the audio thread only,
    /// one buffer at a time.
    private final class BufferConverter: @unchecked Sendable {
        private let converter: AVAudioConverter?
        private let outputFormat: AVAudioFormat

        init(from inputFormat: AVAudioFormat, to outputFormat: AVAudioFormat) {
            self.outputFormat = outputFormat
            converter = inputFormat == outputFormat ? nil : AVAudioConverter(from: inputFormat, to: outputFormat)
        }

        func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            guard let converter else { return buffer }
            let ratio = outputFormat.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up))
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
            nonisolated(unsafe) var supplied = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if supplied {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return buffer
            }
            return status == .error ? nil : output
        }
    }
#endif
