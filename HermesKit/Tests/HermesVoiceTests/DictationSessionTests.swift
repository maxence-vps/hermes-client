import Foundation
import Testing

@testable import HermesVoice

@MainActor
@Suite("DictationSession")
struct DictationSessionTests {
    private let french = Locale(identifier: "fr-FR")

    private func makeSession(_ script: FakeSpeechTranscriber.Script)
        -> (DictationSession, FakeSpeechTranscriber)
    {
        let fake = FakeSpeechTranscriber(script: script)
        return (DictationSession(transcriber: fake), fake)
    }

    @Test("the tap on a ready model listens, the live text builds up, and stop delivers the last phrase")
    func nominalDictation() async {
        let (session, fake) = makeSession(
            .init(
                updates: [
                    .volatile("Bonjour"), .volatile("Bonjour ceci"), .final("Bonjour ceci est"),
                    .volatile("un test"),
                ],
                finalOnStop: "un test."))

        session.tap(locale: french)
        await waitUntil { session.text == "Bonjour ceci est un test" }
        #expect(session.state == .listening)

        await session.stop()
        await waitUntil { session.state == .idle }
        #expect(session.text == "Bonjour ceci est un test.")
        #expect(await fake.calls == [.prepare("fr-FR"), .start("fr-FR"), .stop])
    }

    @Test("a volatile text replaces the previous volatile text and a final one is kept")
    func volatileThenFinal() async {
        let (session, _) = makeSession(
            .init(updates: [.volatile("Bon"), .volatile("Bonjour"), .final("Bonjour,"), .volatile("ceci")]))

        session.tap(locale: french)
        await waitUntil { session.text == "Bonjour, ceci" }
        #expect(session.text == "Bonjour, ceci")
    }

    @Test("a download shows its progress, ends idle with the model ready and does not listen by itself")
    func downloadDoesNotAutoStart() async {
        let (session, fake) = makeSession(
            .init(preparationProgress: [0.25, 0.6, 1], updates: [.volatile("Salut")]))

        session.tap(locale: french)
        await waitUntil {
            let called = await !fake.calls.isEmpty
            return session.state == .idle && called
        }
        #expect(await fake.calls == [.prepare("fr-FR")])
        #expect(session.text == "")

        session.tap(locale: french)
        await waitUntil { session.state == .listening && session.text == "Salut" }
        // The model is known to be ready: no second preparation.
        #expect(await fake.calls == [.prepare("fr-FR"), .start("fr-FR")])
    }

    @Test("progress values are passed on, clamped to 0...1")
    func progressIsClamped() async {
        let (session, _) = makeSession(.init(preparationProgress: [0.4, 7], preparationHangs: true))

        session.tap(locale: french)
        await waitUntil { session.state == .preparing(progress: 1) }
        #expect(session.state == .preparing(progress: 1))
        session.cancel()
    }

    @Test("a tap while preparing cancels the download and goes back to idle")
    func cancelWhilePreparing() async {
        let (session, fake) = makeSession(.init(preparationProgress: [0.3], preparationHangs: true))

        session.tap(locale: french)
        await waitUntil { session.state == .preparing(progress: 0.3) }

        session.tap(locale: french)
        #expect(session.state == .idle)
        await waitUntil { await fake.preparationEnded }
        #expect(await fake.preparationEnded)
        #expect(await fake.calls == [.prepare("fr-FR")])
    }

    @Test("a tap while listening stops the microphone")
    func tapStopsListening() async {
        let (session, fake) = makeSession(.init(updates: [.volatile("Allô")]))

        session.tap(locale: french)
        await waitUntil { session.state == .listening && session.text == "Allô" }

        session.tap(locale: french)
        await waitUntil { session.state == .idle }
        #expect(session.text == "Allô")
        #expect(await fake.calls.last == .stop)
    }

    @Test("cancelling while listening stops the microphone and keeps the text")
    func cancelWhileListening() async {
        let (session, fake) = makeSession(.init(updates: [.final("Un"), .volatile("deux")]))

        session.tap(locale: french)
        await waitUntil { session.text == "Un deux" }
        session.cancel()

        #expect(session.state == .idle)
        #expect(session.text == "Un deux")
        await waitUntil { await fake.listeningEnded }
        #expect(await fake.listeningEnded)
    }

    @Test("each failure becomes a failed state", arguments: [
        DictationError.microphoneDenied, .microphoneRestricted, .unsupportedLanguage("fr-FR"), .modelDownloadFailed,
    ])
    func preparationFailures(error: DictationError) async {
        let (session, _) = makeSession(.init(preparationError: error))

        session.tap(locale: french)
        await waitUntil { session.state == .failed(error) }
        #expect(session.state == .failed(error))
        #expect(!session.isBusy)
    }

    @Test("a failure while listening keeps the text and a new tap tries again")
    func failureWhileListening() async {
        let (session, fake) = makeSession(
            .init(updates: [.final("Début")], listeningError: .recognitionFailed("audio session")))

        session.tap(locale: french)
        await waitUntil { session.state == .failed(.recognitionFailed("audio session")) }
        #expect(session.text == "Début")

        await fake.setScript(.init(updates: [.volatile("Reprise")]))
        session.tap(locale: french)
        await waitUntil { session.state == .listening && session.text == "Reprise" }
        #expect(session.text == "Reprise")
    }

    @Test("an error that is not a DictationError is wrapped")
    func otherErrorsAreWrapped() {
        struct Boom: Error {}
        #expect(DictationError(Boom()) == .recognitionFailed("Boom()"))
        #expect(DictationError(DictationError.microphoneDenied) == .microphoneDenied)
    }

    @Test("dismissing a failure goes back to idle")
    func dismissFailure() async {
        let (session, _) = makeSession(.init(preparationError: .microphoneDenied))

        session.tap(locale: french)
        await waitUntil { session.state == .failed(.microphoneDenied) }
        session.dismissFailure()
        #expect(session.state == .idle)
    }

    @Test("a dictation that ends by itself goes back to idle")
    func endsByItself() async {
        let (session, _) = makeSession(.init(updates: [.final("Fin")], endsAfterUpdates: true))

        session.tap(locale: french)
        await waitUntil { session.state == .idle && session.text == "Fin" }
        #expect(session.text == "Fin")
    }

    @Test("the text of a new listening starts empty, and clearText forgets it")
    func textIsPerListening() async {
        let (session, fake) = makeSession(.init(updates: [.final("Premier")], endsAfterUpdates: true))

        session.tap(locale: french)
        await waitUntil { session.state == .idle && session.text == "Premier" }

        await fake.setScript(.init(updates: [.final("Second")], endsAfterUpdates: true))
        session.tap(locale: french)
        await waitUntil { session.state == .idle && session.text == "Second" }
        #expect(session.text == "Second")

        session.clearText()
        #expect(session.text == "")
    }
}

/// Polls until `condition` holds, for work the session starts in a task of its own.
@MainActor
func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}
