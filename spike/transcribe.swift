// Spike: transcribe a French audio file on-device with SpeechTranscriber.
// Usage: transcribe <audio file> <locale id>
import AVFoundation
import Foundation
import Speech

@main
struct Spike {
    static func main() async {
        do { try await run() } catch {
            print("FAILED: \(error)")
            exit(1)
        }
    }

    static func run() async throws {
        let args = CommandLine.arguments
        let url = URL(fileURLWithPath: args[1])
        let locale = Locale(identifier: args.count > 2 ? args[2] : "fr-FR")
        print("system locale: \(Locale.current.identifier), preferred: \(Locale.preferredLanguages)")
        print("SpeechTranscriber.isAvailable: \(SpeechTranscriber.isAvailable)")

        let dictSupported = await DictationTranscriber.supportedLocales.map(\.identifier).sorted()
        print("DictationTranscriber supported count: \(dictSupported.count), contains fr-FR: \(dictSupported.contains("fr-FR"))")
        let sf = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR"))
        print("SFSpeechRecognizer fr-FR: exists=\(sf != nil) available=\(sf?.isAvailable ?? false) onDevice=\(sf?.supportsOnDeviceRecognition ?? false)")
        print("os: \(ProcessInfo.processInfo.operatingSystemVersionString), physicalMemory: \(ProcessInfo.processInfo.physicalMemory)")

        let supported = await SpeechTranscriber.supportedLocales.map(\.identifier).sorted()
        let installed = await SpeechTranscriber.installedLocales.map(\.identifier).sorted()
        print("supported count: \(supported.count), contains fr-FR: \(supported.contains("fr-FR"))")
        print("installed before: \(installed)")

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: []
        )

        let start = Date()
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            print("model not installed: downloading \(locale.identifier)")
            try await request.downloadAndInstall()
            print("download+install took \(Date().timeIntervalSince(start))s")
        } else {
            print("model already installed")
        }
        print("installed after: \(await SpeechTranscriber.installedLocales.map(\.identifier).sorted())")

        var volatileCount = 0
        var finalText = ""
        let collector = Task {
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    finalText += text
                    print("FINAL: \(text)")
                } else {
                    volatileCount += 1
                    print("volatile: \(text)")
                }
            }
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let file = try AVAudioFile(forReading: url)
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        try await collector.value

        print("RESULT volatile results: \(volatileCount)")
        print("RESULT final text: \(finalText)")
        if finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { exit(2) }
    }
}
