import Foundation
import HermesVoice

/// The decisions of the Apple transcriber that need no speech framework, kept apart so they can be tested
/// anywhere, including on the CI runner (a VM without speech recognition).

/// Which recognizer handles a language.
public enum RecognizerChoice: Equatable, Sendable {
    /// `SpeechTranscriber`, the main recognizer.
    case speech
    /// `DictationTranscriber`, the fallback when the main one cannot handle the language.
    case dictation
    /// Neither supports the language.
    case unsupported

    /// `SpeechTranscriber` when it is available and lists the language, else `DictationTranscriber` when it
    /// lists it, else nothing.
    public static func choose(
        for locale: Locale,
        speechAvailable: Bool,
        speechSupported: [Locale],
        dictationSupported: [Locale]
    ) -> RecognizerChoice {
        if speechAvailable, speechSupported.contains(where: { VoiceLocale.matches($0, locale) }) {
            return .speech
        }
        if dictationSupported.contains(where: { VoiceLocale.matches($0, locale) }) {
            return .dictation
        }
        return .unsupported
    }
}

/// The microphone permission, as both platforms report it.
public enum MicrophoneAuthorization: Equatable, Sendable {
    case notDetermined
    case restricted
    case denied
    case authorized

    /// The error a status stands for, `nil` when the microphone can be used or the user still has to be
    /// asked.
    public var blockingError: DictationError? {
        switch self {
        case .notDetermined, .authorized: nil
        case .restricted: .microphoneRestricted
        case .denied: .microphoneDenied
        }
    }
}

/// How errors from the speech frameworks become `DictationError`s.
public enum SpeechErrorMapping {
    /// An error thrown while the speech model is downloaded and installed. A cancellation is left alone,
    /// every other failure is a failed download.
    public static func downloadError(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        if let error = error as? DictationError { return error }
        return DictationError.modelDownloadFailed
    }

    /// An error thrown while the microphone is open and the speech is analyzed.
    public static func listeningError(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        if let error = error as? DictationError { return error }
        return DictationError.recognitionFailed(error.localizedDescription)
    }
}

extension TranscriptionUpdate {
    /// The update for a result of the recognizer: a final result is fixed, anything else is provisional.
    public init(text: String, isFinal: Bool) {
        self = isFinal ? .final(text) : .volatile(text)
    }
}
