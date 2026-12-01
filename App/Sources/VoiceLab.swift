// Throwaway spike for issue 168 (voice lab). Not meant to be merged.
// One AVAudioEngine: the microphone (optionally voice processed) feeds SpeechAnalyzer, and the agent voice
// (AVSpeechSynthesizer.write) is played through an AVAudioPlayerNode of the SAME engine, so the echo canceller
// has the playback as its reference.
import AVFoundation
import Observation
import Speech
import SwiftUI

enum VoiceLabLaunch {
    /// `--real-app` shows the normal app instead of the lab.
    static var showsRealApp: Bool { CommandLine.arguments.contains("--real-app") }
}

// MARK: - Audio helpers (not main actor: used from audio threads)

/// Converts buffers to a fixed format. Used from one thread at a time.
private final class BufferConverter: @unchecked Sendable {
    private let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var source: AVAudioFormat?

    init(to outputFormat: AVAudioFormat) { self.outputFormat = outputFormat }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == outputFormat { return buffer }
        if source != buffer.format {
            source = buffer.format
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
        }
        guard let converter else { return nil }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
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

/// Seconds of audio given to the analyzer so far (the analyzer timeline).
private final class FeedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    func add(_ seconds: Double) { lock.withLock { value += seconds } }
    var seconds: Double { lock.withLock { value } }
}

/// The agent voice: synthesizer buffers scheduled on a player node.
private final class VoicePlayer: @unchecked Sendable {
    let node = AVAudioPlayerNode()
    let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private let synthesizer = AVSpeechSynthesizer()
    private let converter: BufferConverter
    private let lock = NSLock()
    private var generation = 0
    private var pending = 0
    private var synthesisDone = false

    init() { converter = BufferConverter(to: format) }

    /// Starts speaking. `log` gets progress lines, `finished` is called once everything was played.
    func speak(_ text: String, log: @escaping @Sendable (String) -> Void, finished: @escaping @Sendable () -> Void) {
        let id = lock.withLock {
            generation += 1
            pending = 0
            synthesisDone = false
            return generation
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "fr-FR")
        let started = ContinuousClock.now
        nonisolated(unsafe) var first = true
        node.play()
        synthesizer.write(utterance) { [self] buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            if pcm.frameLength == 0 {
                let done = lock.withLock { () -> Bool in
                    guard id == generation else { return false }
                    synthesisDone = true
                    return pending == 0
                }
                if done { finished() }
                return
            }
            guard let converted = converter.convert(pcm) else {
                log("voice: buffer conversion failed (\(pcm.format))")
                return
            }
            let accepted = lock.withLock { () -> Bool in
                guard id == generation else { return false }
                pending += 1
                return true
            }
            guard accepted else { return }
            if first {
                first = false
                log("voice: first buffer after \(started.duration(to: .now).milliseconds) ms (\(pcm.format.sampleRate) Hz)")
            }
            node.scheduleBuffer(converted, completionCallbackType: .dataPlayedBack) { [self] _ in
                let done = lock.withLock { () -> Bool in
                    guard id == generation else { return false }
                    pending -= 1
                    return pending == 0 && synthesisDone
                }
                if done { finished() }
            }
        }
    }

    /// Stops at once: no more synthesis, player queue cleared.
    func stop() {
        lock.withLock { generation += 1 }
        synthesizer.stopSpeaking(at: .immediate)
        node.stop()
    }
}

private extension Duration {
    var milliseconds: Int { Int((Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15).rounded()) }
}

// MARK: - Model

enum OutputHint: String, CaseIterable, Identifiable {
    case defaultRoute = "Default route"
    case speaker = "Force speaker"
    var id: String { rawValue }
}

@MainActor @Observable
final class VoiceLabModel {
    struct Line: Identifiable {
        let id = UUID()
        let text: String
    }

    var log: [Line] = []
    var route = ""
    var isListening = false
    var isSpeaking = false
    var voiceProcessing = true { didSet { if oldValue != voiceProcessing { settingChanged("voice processing") } } }
    var bargeIn = true
    var output = OutputHint.defaultRoute { didSet { if oldValue != output { applyOutput() } } }

    private let origin = ContinuousClock.now
    private let voice = VoicePlayer()
    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var feed: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Never>?
    private var clock = FeedClock()
    private var inUtterance = false
    private var observers: [any NSObjectProtocol] = []
    private let paragraph = """
        Bonjour, je suis l'assistant Hermes. Je vais lire un paragraphe assez long pour que vous puissiez \
        m'interrompre. Aujourd'hui, nous testons si l'appareil m'entend parler pendant que je parle, et combien \
        de temps il faut pour que ma voix s'arrête quand vous prenez la parole. Si la suppression d'écho \
        fonctionne, la transcription ne devrait contenir que votre voix, et jamais mes propres phrases. \
        Vous pouvez maintenant essayer de me couper la parole, à voix haute et distincte, quand vous voulez.
        """

    init() {
        observe(Notification.Name.AVAudioEngineConfigurationChange.rawValue) { _ in "engine configuration change" }
        #if os(iOS)
            observe(AVAudioSession.interruptionNotification.rawValue) { note in
                "session interruption \(note.userInfo?[AVAudioSessionInterruptionTypeKey] ?? "?") "
                    + "(options \(note.userInfo?[AVAudioSessionInterruptionOptionKey] ?? "-"))"
            }
            observe(AVAudioSession.routeChangeNotification.rawValue) { note in
                "route change, reason \(note.userInfo?[AVAudioSessionRouteChangeReasonKey] ?? "?")"
            }
        #endif
        refreshRoute()
    }

    private func observe(_ name: String, describe: @escaping @Sendable (Notification) -> String) {
        let token = NotificationCenter.default.addObserver(
            forName: Notification.Name(name), object: nil, queue: .main
        ) { [weak self] note in
            let text = describe(note)
            MainActor.assumeIsolated {
                self?.add(text)
                self?.refreshRoute()
            }
        }
        observers.append(token)
    }

    // MARK: Log and route

    func add(_ text: String) {
        let ms = origin.duration(to: .now).milliseconds
        log.append(Line(text: String(format: "%4d.%03d  ", ms / 1000, ms % 1000) + text))
    }

    func refreshRoute() {
        #if os(iOS)
            let current = AVAudioSession.sharedInstance().currentRoute
            let inputs = current.inputs.map { "\($0.portName) [\($0.portType.rawValue)]" }.joined(separator: ", ")
            let outputs = current.outputs.map { "\($0.portName) [\($0.portType.rawValue)]" }.joined(separator: ", ")
            route = "In: \(inputs.isEmpty ? "none" : inputs)\nOut: \(outputs.isEmpty ? "none" : outputs)"
        #else
            route = "macOS: system default input and output devices"
        #endif
    }

    private func settingChanged(_ name: String) {
        add("\(name) -> \(voiceProcessing); applies when the engine starts again")
        stopAll()
    }

    private func applyOutput() {
        #if os(iOS)
            do {
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(output == .speaker ? .speaker : .none)
                add("output hint: \(output.rawValue)")
            } catch {
                add("output hint failed: \(error.localizedDescription)")
            }
            refreshRoute()
        #endif
    }

    // MARK: Engine

    private func ensureEngine() throws -> AVAudioEngine {
        if let engine { return engine }
        #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .allowBluetoothA2DP])
            try session.setActive(true)
            applyOutput()
        #endif
        let engine = AVAudioEngine()
        try engine.inputNode.setVoiceProcessingEnabled(voiceProcessing)
        engine.attach(voice.node)
        engine.connect(voice.node, to: engine.mainMixerNode, format: voice.format)
        engine.prepare()
        try engine.start()
        self.engine = engine
        let format = engine.inputNode.outputFormat(forBus: 0)
        add("engine started, voice processing \(engine.inputNode.isVoiceProcessingEnabled), input \(format.sampleRate) Hz \(format.channelCount) ch")
        refreshRoute()
        return engine
    }

    // MARK: Listening

    func startListening() {
        guard !isListening else { return }
        Task {
            do {
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                }
                guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                    add("microphone not authorized")
                    return
                }
                let transcriber = SpeechTranscriber(
                    locale: Locale(identifier: "fr-FR"), transcriptionOptions: [],
                    reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    add("downloading the fr-FR speech model")
                    try await request.downloadAndInstall()
                }
                let analyzer = SpeechAnalyzer(modules: [transcriber])
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
                let (inputs, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
                let engine = try ensureEngine()
                let clock = FeedClock()
                self.clock = clock
                self.analyzer = analyzer
                self.feed = feed
                Self.installTap(on: engine.inputNode, to: format, feed: feed, clock: clock)
                results = Task { [weak self] in
                    do {
                        for try await result in transcriber.results {
                            let end = result.range.end.seconds
                            self?.handle(
                                text: String(result.text.characters), isFinal: result.isFinal, audioEnd: end)
                        }
                    } catch {
                        self?.add("transcriber error: \(error.localizedDescription)")
                    }
                }
                try await analyzer.start(inputSequence: inputs)
                isListening = true
                inUtterance = false
                add("listening (fr-FR, volatile + fast results), analyzer format \(format?.sampleRate ?? 0) Hz")
            } catch {
                add("start failed: \(error.localizedDescription)")
                stopAll()
            }
        }
    }

    /// A nonisolated function so the tap closure is not main-actor isolated (it runs on an audio thread).
    private nonisolated static func installTap(
        on node: AVAudioInputNode, to format: AVAudioFormat?, feed: AsyncStream<AnalyzerInput>.Continuation,
        clock: FeedClock
    ) {
        let micFormat = node.outputFormat(forBus: 0)
        let converter = BufferConverter(to: format ?? micFormat)
        node.installTap(onBus: 0, bufferSize: 2048, format: micFormat) { buffer, _ in
            guard let converted = converter.convert(buffer) else { return }
            clock.add(Double(converted.frameLength) / converted.format.sampleRate)
            feed.yield(AnalyzerInput(buffer: converted))
        }
    }

    private func handle(text: String, isFinal: Bool, audioEnd: Double) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let received = ContinuousClock.now
        let lag = Int(((clock.seconds - audioEnd) * 1000).rounded())
        if !inUtterance {
            inUtterance = true
            add("---- speech start")
        }
        let heard = isSpeaking ? " HEARD WHILE SPEAKING" : ""
        add("\(isFinal ? "FINAL   " : "volatile") \"\(trimmed)\"  [audio-to-text lag \(lag) ms]\(heard)")
        if isSpeaking, bargeIn {
            stopVoice()
            add("barge-in: voice stopped \(received.duration(to: .now).milliseconds) ms after the first recognized word")
        }
        if isFinal {
            inUtterance = false
            add("---- speech end (final)")
        }
    }

    func stopAll() {
        stopVoice()
        feed?.finish()
        feed = nil
        results?.cancel()
        results = nil
        if let analyzer {
            self.analyzer = nil
            Task { await analyzer.cancelAndFinishNow() }
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.detach(voice.node)
            self.engine = nil
        }
        #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        if isListening { add("stopped") }
        isListening = false
        inUtterance = false
        refreshRoute()
    }

    // MARK: Speaking

    func speak() {
        do {
            _ = try ensureEngine()
        } catch {
            add("engine failed: \(error.localizedDescription)")
            return
        }
        voice.stop()
        isSpeaking = true
        add("==== voice starts (listening: \(isListening))")
        voice.speak(
            paragraph,
            log: { [weak self] text in Task { @MainActor in self?.add(text) } },
            finished: { [weak self] in
                Task { @MainActor in
                    guard let self, self.isSpeaking else { return }
                    self.isSpeaking = false
                    self.add("==== voice ended (played to the end)")
                }
            })
    }

    func stopVoice() {
        voice.stop()
        if isSpeaking {
            isSpeaking = false
            add("==== voice stopped")
        }
    }
}

// MARK: - View

struct VoiceLabView: View {
    @State private var model = VoiceLabModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Voice lab (spike, issue 168)").font(.headline)
            HStack {
                Button("Start listening") { model.startListening() }.disabled(model.isListening)
                Button("Stop") { model.stopAll() }
            }
            HStack {
                Button("Speak paragraph") { model.speak() }.disabled(model.isSpeaking)
                Button("Stop speaking") { model.stopVoice() }
            }
            .buttonStyle(.bordered)
            Toggle("Voice processing (echo cancellation)", isOn: $model.voiceProcessing)
            Toggle("Barge-in stops the voice", isOn: $model.bargeIn)
            Picker("Output", selection: $model.output) {
                ForEach(OutputHint.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Text(model.route).font(.caption.monospaced()).textSelection(.enabled)
                Spacer()
                Button("Refresh") { model.refreshRoute() }.font(.caption)
            }
            Divider()
            HStack {
                Text("Log").font(.subheadline)
                Spacer()
                ShareLink(item: model.log.map(\.text).joined(separator: "\n"))
                Button("Clear") { model.log.removeAll() }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.log) { line in
                            Text(line.text)
                                .font(.caption.monospaced())
                                .foregroundStyle(line.text.contains("HEARD WHILE SPEAKING") ? Color.red : Color.primary)
                                .textSelection(.enabled)
                                .id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.log.count) {
                    if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .padding()
    }
}
