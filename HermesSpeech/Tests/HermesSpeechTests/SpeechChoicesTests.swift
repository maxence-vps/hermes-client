import Foundation
import HermesVoice
import Testing

@testable import HermesSpeech

@Suite("RecognizerChoice")
struct RecognizerChoiceTests {
    private let french = Locale(identifier: "fr-FR")
    private let speech = ["en_US", "fr_FR"].map(Locale.init(identifier:))
    private let dictation = ["en_US", "fr_FR", "fr_BE", "pt_PT"].map(Locale.init(identifier:))

    @Test("the main recognizer handles a language it lists, whatever the identifier separator")
    func speechWins() {
        let choice = RecognizerChoice.choose(
            for: french, speechAvailable: true, speechSupported: speech, dictationSupported: dictation)
        #expect(choice == .speech)
    }

    @Test("the dictation recognizer takes over when the main one is unavailable")
    func dictationWhenSpeechUnavailable() {
        let choice = RecognizerChoice.choose(
            for: french, speechAvailable: false, speechSupported: speech, dictationSupported: dictation)
        #expect(choice == .dictation)
    }

    @Test("the dictation recognizer takes over for a language the main one does not list")
    func dictationForOtherLanguage() {
        let choice = RecognizerChoice.choose(
            for: Locale(identifier: "pt-PT"), speechAvailable: true, speechSupported: speech,
            dictationSupported: dictation)
        #expect(choice == .dictation)
    }

    @Test("a language neither recognizer lists is unsupported")
    func unsupported() {
        let choice = RecognizerChoice.choose(
            for: Locale(identifier: "xx-XX"), speechAvailable: true, speechSupported: speech,
            dictationSupported: dictation)
        #expect(choice == .unsupported)
    }

    @Test("with nothing supported, everything is unsupported")
    func nothingSupported() {
        let choice = RecognizerChoice.choose(
            for: french, speechAvailable: false, speechSupported: [], dictationSupported: [])
        #expect(choice == .unsupported)
    }
}

@Suite("MicrophoneAuthorization")
struct MicrophoneAuthorizationTests {
    @Test("only a refused or restricted microphone blocks")
    func blockingErrors() {
        #expect(MicrophoneAuthorization.authorized.blockingError == nil)
        #expect(MicrophoneAuthorization.notDetermined.blockingError == nil)
        #expect(MicrophoneAuthorization.denied.blockingError == .microphoneDenied)
        #expect(MicrophoneAuthorization.restricted.blockingError == .microphoneRestricted)
    }
}

@Suite("SpeechErrorMapping")
struct SpeechErrorMappingTests {
    private struct Boom: LocalizedError {
        var errorDescription: String? { "boom" }
    }

    @Test("any failure while downloading is a failed download")
    func downloadFailure() {
        #expect(SpeechErrorMapping.downloadError(Boom()) as? DictationError == .modelDownloadFailed)
        #expect(
            SpeechErrorMapping.downloadError(URLError(.notConnectedToInternet)) as? DictationError
                == .modelDownloadFailed)
    }

    @Test("a dictation error and a cancellation pass through unchanged")
    func passThrough() {
        #expect(
            SpeechErrorMapping.downloadError(DictationError.microphoneDenied) as? DictationError
                == .microphoneDenied)
        #expect(SpeechErrorMapping.downloadError(CancellationError()) is CancellationError)
        #expect(SpeechErrorMapping.listeningError(CancellationError()) is CancellationError)
        #expect(
            SpeechErrorMapping.listeningError(DictationError.unsupportedLanguage("fr-FR")) as? DictationError
                == .unsupportedLanguage("fr-FR"))
    }

    @Test("a failure while listening keeps its message")
    func listeningFailure() {
        #expect(SpeechErrorMapping.listeningError(Boom()) as? DictationError == .recognitionFailed("boom"))
    }
}

@Suite("TranscriptionUpdate mapping")
struct TranscriptionUpdateMappingTests {
    @Test("a final result is fixed and the others are provisional")
    func finalOrVolatile() {
        #expect(TranscriptionUpdate(text: "Bonjour", isFinal: true) == .final("Bonjour"))
        #expect(TranscriptionUpdate(text: "Bonj", isFinal: false) == .volatile("Bonj"))
    }
}
