# Research: text-to-speech for spoken replies (#159)

Part of the voice map #144, stage 2. Scope: on-device TTS facts for speaking assistant replies while they stream in.

**Legend.** *Verified* = read on a developer.apple.com page (linked) while writing this note. *Unverified* = not confirmed by a fetched source (recalled from older SDKs or community knowledge). *Device* = needs a real iPhone/Mac to settle.

**SDK caveat.** The Apple doc pages fetched show availability from iOS 7 to iOS 17 for the symbols below, and a forum thread about macOS 26.6. I found **no page describing a speech-synthesis change specific to the iOS 27 / macOS 27 SDK**. Everything below is therefore "known up to iOS 26 / current docs"; whether 27 adds a voice tier or a new API is **unverified**.

## 1. Voices, quality tiers, downloads

Verified:
- `AVSpeechSynthesisVoiceQuality` has exactly three cases in the current docs: `default` ("basic quality voice available on the device by default"), `enhanced` ("you must download to use") and `premium` ("you must download to use"). [AVSpeechSynthesisVoiceQuality](https://developer.apple.com/documentation/avfaudio/avspeechsynthesisvoicequality)
- No fourth tier appears in that enum. Personal Voice is not a quality tier but a trait: `voiceTraits.contains(.isPersonalVoice)`. [AVSpeechSynthesisVoice](https://developer.apple.com/documentation/avfaudio/avspeechsynthesisvoice), [WWDC23 10033](https://developer.apple.com/videos/play/wwdc2023/10033)
- Voice properties: `identifier`, `name`, `language` (BCP 47), `quality`, `gender`, `voiceTraits`, `audioFileSettings`. `AVSpeechSynthesisVoice.speechVoices()` lists the voices *available on the device* (so only those installed). Lookups: `init?(identifier:)`, `init?(language:)`, `currentLanguageCode()`.
- Personal Voice: generated on-device, shows up among the system voices; the app must call `AVSpeechSynthesizer.requestPersonalVoiceAuthorization` (iOS 17+, macOS 14+) and check `personalVoiceAuthorizationStatus`. Apple says usage is sensitive and meant primarily for augmentative/alternative communication apps. [requestPersonalVoiceAuthorization](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/requestpersonalvoiceauthorization(completionhandler:)), [WWDC23 10033](https://developer.apple.com/videos/play/wwdc2023/10033)
- `AVSpeechSynthesizer.availableVoicesDidChangeNotification` fires when the user deletes or downloads a voice (WWDC23 10033), so a voice picker can refresh live.
- Third-party voices from a speech synthesis provider audio unit (iOS 16+) also appear in `AVSpeechSynthesizer`. [AVSpeechSynthesisProviderAudioUnit](https://developer.apple.com/documentation/avfaudio/avspeechsynthesisprovideraudiounit)
- Forum report: on macOS 26.6.2, in a sandboxed Mac Catalyst app, an *enhanced* voice (`com.apple.voice.enhanced.en-GB.Daniel`) produced silent audio; fine with the sandbox off. Apple DTS asked whether 26.7 / 27.0 are affected; open, FB24653879. Relevant if the macOS target is sandboxed. [thread 844422](https://developer.apple.com/forums/thread/844422)

Not found in any API doc (so, as far as the docs show, an app **cannot trigger** a download through AVFoundation; it can only suggest it) — treat as **unverified by an explicit statement**:
- Download path is user-driven: Settings > Accessibility > Spoken Content > Voices (iOS), System Settings > Accessibility > Spoken Content > System Voice > Manage Voices (macOS). Seen in third-party how-tos only.
- Voice sizes and which French voices exist (fr-FR, fr-CA, fr-BE, ...) and at which tier: **unverified** (not listed in the API docs; "Languages Supported by VoiceOver" is linked from the voice page). Enumerate at runtime instead.
- Offline behavior: system voices are on-device; nothing fetched says otherwise, but there is no doc statement. **Device**: confirm with airplane mode, incl. a downloaded enhanced voice.

## 2. Speaking sentence by sentence while a reply streams

Verified ([AVSpeechSynthesizer](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer), [AVSpeechSynthesizerDelegate](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizerdelegate), [AVSpeechUtterance](https://developer.apple.com/documentation/avfaudio/avspeechutterance)):
- The synthesizer keeps an internal **queue**; `speak(_:)` while speaking enqueues, utterances play in order. So: cut the stream into sentences and `speak` each as it completes.
- Utterance config: `voice`, `rate`, `pitchMultiplier`, `volume`, `preUtteranceDelay`, `postUtteranceDelay`, `prefersAssistiveTechnologySettings`. Constants `AVSpeechUtteranceMinimumSpeechRate`, `...DefaultSpeechRate`, `...MaximumSpeechRate` exist.
- Delegate callbacks (all optional): `didStart`, `willSpeakRangeOfSpeechString` (word/unit boundary, gives an `NSRange` and the utterance), a marker callback, `didPause`, `didContinue`, `didFinish`, `didCancel`.
- Control: `pauseSpeaking(at:)`, `continueSpeaking()`, `stopSpeaking(at:)` with `AVSpeechBoundary` (`.immediate` / `.word`). Docs: stopping "remove[s] all remaining utterances in the queue". `isSpeaking` (true while paused with utterances left) and `isPaused`.
- "The system doesn't automatically retain the speech synthesizer": keep a strong reference until speech ends.
- Audio session: `usesApplicationAudioSession = false` lets the system create its own session and handle interruptions, mixing and ducking; `true` means the app manages it. `mixToTelephonyUplink`, `outputChannels` also exist.
- SSML via `AVSpeechUtterance(ssmlRepresentation:)` (`<break>`, `<prosody>`), iOS 16+.

Unverified (not in the fetched pages):
- Numeric ranges: rate 0.0...1.0 with default 0.5, pitch 0.5...2.0 (recalled, not read; use the constants for rate and clamp pitch).
- Barge-in recipe: `stopSpeaking(at: .immediate)` should fire `didCancel` for the current and queued utterances; the exact count/order of `didCancel` calls is **Device**.
- Whether `.immediate` cuts mid-word with an audible click; latency from `speak` to first audio; gap between consecutive queued utterances (prosody across sentence boundaries). **Device**.
- Behavior when the app is backgrounded, locked, or during a call/dictation (the voice mode will also use the microphone: session category/mode, echo of TTS into the dictation input). **Device**.
- Where `willSpeakRange` ranges point when the utterance was built from an `NSAttributedString`/SSML. **Device**.

## 3. Newer API?

Verified: AVFAudio exposes `AVSpeechSynthesizer.write(_:toBufferCallback:)` and `write(_:toBufferCallback:toMarkerCallback:)`, which deliver `AVAudioBuffer`s (and `AVSpeechSynthesisMarker` metadata) instead of playing, "for storage or further speech synthesis processing". [write(_:toBufferCallback:)](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/write(_:tobuffercallback:)), [usesApplicationAudioSession page list](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/usesapplicationaudiosession)

Not found: any replacement for `AVSpeechSynthesizer` in the 26/27 SDKs. The new speech APIs I know of (SpeechAnalyzer) are speech-to-text. Existence of an iOS 27 TTS API is **unverified**; re-check the 27 release notes / WWDC26 sessions on a machine with the 27 SDK.

What `write` would buy: own the audio (route via `AVAudioEngine`, mix with the mic path, cancel by dropping buffers, measure real latency). Cost: you handle playback, interruption and ducking yourself. **Device/unverified**: whether `write` buffers are produced for enhanced/premium and Personal Voice voices, and the buffer format (`audioFileSettings` of the voice describes it).

## 4. Language handling

Verified: `AVSpeechSynthesisVoice(language:)` takes a BCP 47 code and returns an optional voice; `init?(identifier:)` is optional too; `voice` on the utterance is optional. `language` on the voice is a BCP 47 locale (e.g. `fr-FR`). [AVSpeechSynthesisVoice](https://developer.apple.com/documentation/avfaudio/avspeechsynthesisvoice)

Unverified / Device:
- Which voice `init(language: "fr-FR")` picks when several qualities are installed (docs fetched do not say it prefers the highest quality). Safer: filter `speechVoices()` by language prefix, sort by `quality.rawValue` descending, pick first.
- Fallback when no French voice is installed: `init(language:)` returns `nil`, or `voice = nil` falls back to the system default voice (likely wrong language). Plan: detect with `speechVoices()`, and show a hint pointing to Settings.
- Mixed-language text (French reply with English terms/code): one utterance uses one voice; no automatic per-word switching is documented. Options: split by language (`NLLanguageRecognizer`) into separate utterances with distinct voices, or accept the accent. **Device**: how the French voice pronounces English words.
- Markdown/code in replies must be stripped or summarized before speaking (our own text processing, testable off-device).

## 5. Swift 6 concurrency and Linux testability

- Verified: `AVSpeechSynthesizerDelegate` is declared `NSObjectProtocol, Sendable`; `AVSpeechSynthesisVoice` conforms to `Sendable`. `AVSpeechSynthesizer.delegate` is `(any AVSpeechSynthesizerDelegate)?`.
- Unverified: actor isolation annotations of the delegate methods and of `AVSpeechSynthesizer` itself in the 27 SDK; whether callbacks arrive on the main thread; whether the SDK marks the delegate methods `@MainActor`. **Device/Xcode**: compile a stub under Swift 6 strict concurrency (a build, not possible on this VM). Expected friction (hypothesis): the delegate must be a `Sendable` `NSObject` subclass, so a `@MainActor` view-model cannot conform directly; use a small `final class ... : NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable` that forwards events into an `AsyncStream` / `@MainActor` callback.
- Linux: AVFAudio does not exist, so only a protocol seam is testable, as for dictation. Suggested seam: `protocol SpeechSynthesizing { func speak(_ sentence: String, language: String); func stopImmediately(); var events: AsyncStream<SpeechEvent> { get } }`, with a fake for tests. Pure logic testable on Linux: sentence segmentation of a token stream, markdown stripping, queue/barge-in state machine, voice ranking given a list of `(id, language, quality)` value types.

## Recommendation for the voice mode

1. Use `AVSpeechSynthesizer` with its built-in queue: one utterance per completed sentence, flush on sentence punctuation, with a length/time cap so long sentences still start. No newer replacement is documented; revisit only if the 27 release notes show one.
2. Barge-in = `stopSpeaking(at: .immediate)` plus clearing our own pending-sentence buffer; treat `didCancel` as the signal, not `didFinish`. Keep the synthesizer strongly retained in one long-lived object.
3. Voice selection: filter by the configured voice language (same setting as dictation), rank by quality (premium > enhanced > default), exclude Personal Voice (authorization prompt, intended for AAC). Observe `availableVoicesDidChangeNotification`. If only `default` is installed, say so in settings and point to the system voice download screen; do not promise an in-app download.
4. Keep `write(_:toBufferCallback:)` as a later option if we need to own the audio route (echo cancellation with the mic), not as the first implementation.
5. Put the synthesizer behind a protocol (`SpeechSynthesizing`) and keep segmentation and the barge-in state machine in pure Swift for Linux tests.

## Open points for a real device

- French voices actually available per tier, their download sizes, and fully offline playback (airplane mode).
- Which voice `init(language:)` returns with several tiers installed; behavior with no French voice.
- `stopSpeaking(.immediate)` behavior: `didCancel` count, audible artifacts, latency to silence.
- Gap/prosody between queued sentences; latency from first `speak` to first audio.
- Real rate/pitch ranges and which rate feels natural per tier.
- Audio session with the microphone active (dictation and TTS together), `usesApplicationAudioSession` true vs false, echo, backgrounding, interruptions.
- Swift 6 strict-concurrency compile of the delegate and callback threading in the 27 SDK.
- macOS sandbox + enhanced/premium voices silent (forum 844422): check on 27.
- Whether the 27 SDK adds a voice tier or a TTS API.
- `write(...)` with enhanced/premium voices and the buffer format.
- Mixed French/English pronunciation.
