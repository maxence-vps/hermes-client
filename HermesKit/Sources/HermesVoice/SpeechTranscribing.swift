import Foundation

/// A piece of live transcription.
public enum TranscriptionUpdate: Equatable, Sendable {
    /// A provisional text for the phrase being spoken. It is replaced by the next update.
    case volatile(String)
    /// A text the recognizer will not change anymore.
    case final(String)
}

/// Why a dictation could not start or stopped.
public enum DictationError: Error, Equatable, Sendable {
    /// The user refused the microphone permission.
    case microphoneDenied
    /// The microphone is blocked by the system (parental controls, a profile).
    case microphoneRestricted
    /// The language, or the whole recognizer, is not available on this device. `language` is the locale
    /// identifier that was asked for.
    case unsupportedLanguage(String)
    /// The speech model could not be downloaded (offline, no space left).
    case modelDownloadFailed
    /// Anything else, with a message for logs.
    case recognitionFailed(String)

    /// The error as a `DictationError`: a `DictationError` stays as it is, any other error is wrapped.
    public init(_ error: any Error) {
        if let error = error as? DictationError {
            self = error
        } else {
            self = .recognitionFailed(String(describing: error))
        }
    }
}

extension DictationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Microphone access was denied."
        case .microphoneRestricted: "Microphone access is restricted on this device."
        case let .unsupportedLanguage(language): "Dictation in \(language) is not available on this device."
        case .modelDownloadFailed: "The speech model could not be downloaded."
        case let .recognitionFailed(message): "Dictation failed: \(message)"
        }
    }
}

/// Turns speech into text on the device. The Apple implementation lives in the `HermesSpeech` package;
/// `FakeSpeechTranscriber` replays a script for tests and previews.
///
/// The protocol never sees audio: the implementation owns the microphone.
public protocol SpeechTranscribing: Sendable {
    /// The languages the transcriber can recognize.
    func supportedLocales() async -> [Locale]

    /// The languages whose model is already on the device.
    func installedLocales() async -> [Locale]

    /// Gets everything `start` needs for `locale`: the microphone permission first, then the speech model.
    ///
    /// The stream yields the download progress (0 to 1) only while a model is downloaded, and finishes when
    /// everything is ready: it finishes at once, without a value, when there is nothing to download. It
    /// throws a `DictationError`. Ending the iteration early cancels the download.
    func prepare(locale: Locale) async -> AsyncThrowingStream<Double, any Error>

    /// Listens to the microphone and transcribes it. The stream finishes after `stop()` once the last text
    /// was delivered, and throws a `DictationError` if the dictation fails. Ending the iteration early
    /// stops the microphone.
    func start(locale: Locale) async -> AsyncThrowingStream<TranscriptionUpdate, any Error>

    /// Ends the listening and lets the last text come out through the `start` stream.
    func stop() async
}
