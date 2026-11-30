import HermesSpeech
import HermesVoice
import Observation
import SwiftUI

/// The voice features of the app: the dictation session, shared because there is one microphone, and the
/// voice language. Built once at the root and read through the environment.
@MainActor
@Observable
final class VoiceService {
    let session: DictationSession
    private(set) var languageSetting: VoiceLanguageSetting

    @ObservationIgnored let transcriber: any SpeechTranscribing
    @ObservationIgnored private let storage: any VoiceLanguageStorage
    /// The language of the last dictation, so a tap that stops it does not have to resolve it again.
    @ObservationIgnored private var lastLocale: Locale?

    init(
        transcriber: any SpeechTranscribing = AppleSpeechTranscriber(),
        storage: any VoiceLanguageStorage = UserDefaultsVoiceLanguageStorage()
    ) {
        self.transcriber = transcriber
        self.storage = storage
        session = DictationSession(transcriber: transcriber)
        languageSetting = storage.load()
    }

    func setLanguage(_ setting: VoiceLanguageSetting) {
        languageSetting = setting
        storage.save(setting)
    }

    /// The tap on the mic button. Stopping or cancelling acts at once; starting first works out the language.
    func tapMicrophone() {
        if session.isBusy {
            session.tap(locale: lastLocale ?? .current)
            return
        }
        Task {
            let locale = await dictationLocale()
            lastLocale = locale
            session.tap(locale: locale)
        }
    }

    /// The language to dictate in: the chosen one, or the first preferred language the transcriber supports.
    func dictationLocale() async -> Locale {
        VoiceLocale.resolve(
            setting: languageSetting,
            preferredLanguages: Locale.preferredLanguages,
            supported: await transcriber.supportedLocales()
        ) ?? .current
    }

    /// The phase the composer shows. A failure shows as idle: its notice is shown apart.
    var phase: DictationPhase {
        switch session.state {
        case .idle, .failed: .idle
        case let .preparing(progress): .preparing(progress: progress)
        case .listening: .listening
        }
    }

    /// The failure to tell the user about, if the last dictation failed.
    var failure: DictationError? {
        if case let .failed(error) = session.state { error } else { nil }
    }
}

private struct VoiceServiceKey: EnvironmentKey {
    static let defaultValue: VoiceService? = nil
}

extension EnvironmentValues {
    /// The voice features, `nil` where none were provided (previews, tests): the composer then has no mic.
    var voiceService: VoiceService? {
        get { self[VoiceServiceKey.self] }
        set { self[VoiceServiceKey.self] = newValue }
    }
}

/// The notice shown above the composer when the dictation failed.
struct DictationNotice: View {
    let error: DictationError
    let retry: () -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        ComposerStatus {
            switch error {
            case .microphoneDenied, .microphoneRestricted:
                Text("Allow the microphone in Settings to dictate.")
                Button("Open Settings", action: openSettings)
            case let .unsupportedLanguage(identifier):
                Text("Dictation in \(Self.languageName(identifier)) isn't available on this device.")
            case .modelDownloadFailed:
                Text("Couldn't download the model.")
                Button("Retry", action: retry)
            case .recognitionFailed:
                Text("Dictation stopped unexpectedly.")
                Button("Retry", action: retry)
            }
        }
    }

    private func openSettings() {
        #if os(iOS)
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        #else
            // Not documented by Apple, to check on a Mac: the Privacy pane of the microphone.
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                openURL(url)
            }
        #endif
    }

    static func languageName(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }
}
