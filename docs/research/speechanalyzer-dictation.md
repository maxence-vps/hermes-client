# Research: SpeechAnalyzer on-device dictation facts

Resolves issue #145 (child of #144). Research date: 2026-11-30. Doc-only research, nothing compiled or run.

**Scope caveat.** Apple's pages were read via web extraction. `SpeechAnalyzer`, `SpeechTranscriber`, `DictationTranscriber` and `AssetInventory` pages list **iOS/macOS 26.0+**. The iOS/macOS **27** additions found are only `CaptureInputSequenceProvider`, `AssetInputSequenceProvider` and `AnalyzerInputConverter` ("Speech updates", June 2026). I found no iOS 27 doc saying the iOS 26 behaviour below changed, but I did not see a full 27 diff either. Treat 26 facts as "believed still true on 27".

Legend: **[V]** = verified in an Apple primary source (linked). **[S]** = secondary source (blog/sample), not Apple. **[?]** = unverified, needs a real device.

## 1. Which API for live dictation

- **[V]** `SpeechAnalyzer` (a `final actor`) manages the session; modules (`SpeechTranscriber`, `DictationTranscriber`, `SpeechDetector`) are attached to it. Input is an `AsyncSequence` you populate, output is an `AsyncSequence` on the module. [SpeechAnalyzer](https://developer.apple.com/documentation/speech/speechanalyzer), [WWDC25 277](https://developer.apple.com/videos/play/wwdc2025/277/)
- **[V]** `SpeechTranscriber`: Apple's new on-device model, built for long-form/distant audio and low-latency live transcription. Needs supported hardware: check `SpeechTranscriber.isAvailable` / `supportedLocales`; if unsupported, "consider disabling the feature or using `DictationTranscriber`". [SpeechTranscriber](https://developer.apple.com/documentation/speech/speechtranscriber)
- **[V]** `DictationTranscriber`: same models as system dictation / on-device `SFSpeechRecognizer`; does not support locales that `SFSpeechRecognizer` only supports via network; no need to tell users to enable Siri/keyboard dictation (WWDC25 277). Has content hints, `AnalysisContext.contextualStrings` and custom language models. [DictationTranscriber](https://developer.apple.com/documentation/speech/dictationtranscriber)
- **Recommendation for Hermes:** `SpeechTranscriber` as primary (fr-FR is supported, see §2), `DictationTranscriber` as fallback when `isAvailable == false` or the locale is missing. The same `ensureModel` code works for both since both are `LocaleDependentSpeechModule`.

### Volatile vs final results
- **[V]** `SpeechTranscriber(locale:transcriptionOptions:reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])`, or presets such as `.progressiveLiveTranscription` (WWDC25 277 code samples). Results arrive on `transcriber.results` (`some Sendable & AsyncSequence<Result, any Error>`).
- **[V]** Volatile = real-time guesses that get replaced, final = settled text (WWDC25 277). The transcriber does not accumulate a transcript; each result covers an audio time range and the app merges them. [Recognizing speech in live audio](https://developer.apple.com/documentation/speech/recognizing-speech-in-live-audio) (iOS 27 sample; its `DictationTranscriber.Preset.progressiveLongDictation` does the same).
- **[V]** Typical loop: `result.text` is an `AttributedString`; `result.isFinal` selects between replacing the volatile buffer and appending to the final text (WWDC25 277; [S] Qiita article below shows the same).
- **[V]** Stop sequence: `analyzeSequence(...)` returns the last audio time, then `finalizeAndFinish(through:)` (or `finalizeAndFinishThroughEndOfInput()`). [S] skipping finalize loses the last words (7minai).

### Audio input and format conversion
- **[V] iOS 26 path (WWDC25 277):** `AVAudioEngine.inputNode.installTap` → yield `AVAudioPCMBuffer` → convert to `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])` with `AVAudioConverter` → `AnalyzerInput(buffer:)` → `AsyncStream<AnalyzerInput>` → `analyzer.start(inputSequence:)`. On iOS the session is `.playAndRecord`, mode `.spokenAudio`.
- **[S]** Mic format (often 48 kHz) usually does not match the analyzer format; skipping conversion reportedly yields no transcription and no error ([Qiita](https://qiita.com/simplememo/items/30c9cb778cc2e614533d), [sample repo](https://github.com/simplememofast/ios26-speechanalyzer-live-mic)).
- **[V] iOS/macOS 27 path:** new `CaptureInputSequenceProvider` (`providerWithSession(from: AVCaptureDevice, compatibleWith:)`, exposes `analyzerInputs` and the `AVCaptureSession`), `AssetInputSequenceProvider` (files), and `AnalyzerInputConverter` (converts `AVAudioBuffer` to supported `AnalyzerInput`). They remove the manual tap/converter code. [CaptureInputSequenceProvider](https://developer.apple.com/documentation/speech/captureinputsequenceprovider), [AnalyzerInputConverter](https://developer.apple.com/documentation/speech/analyzerinputconverter), [Speech updates](https://developer.apple.com/documentation/updates/speech)
- **[V]** The iOS 27 sample states it **does not run in the iOS Simulator**; a physical device on 27 is needed. It asks mic permission with `AVCaptureDevice.requestAccess(for: .audio)`.
- Decision to take later: if the deployment target is 27 only, prefer `CaptureInputSequenceProvider`; keep `AVAudioEngine` only if we need its tap for something else (e.g. level meter, recording to disk).

## 2. Locale and model assets (the fr-FR / English-system question)

- **[V]** The locale is an explicit parameter of the transcriber init; it is not derived from the system language. WWDC25 uses `Locale.current` only for convenience. Nothing in the Apple docs ties recognition to the device language matching. So an English-system iPhone can request `Locale(identifier: "fr-FR")`.
- **[V]** `SpeechTranscriber.supportedLocales` (downloadable included) vs `installedLocales` (on device) vs `supportedLocale(equivalentTo:)`. Compare via `identifier(.bcp47)`, as in the WWDC sample. [SpeechTranscriber](https://developer.apple.com/documentation/speech/speechtranscriber)
- **[V]** Apple's JSON docs list `fr-FR` among available languages for `SpeechTranscriber.supportedLocales` ([supportedLocales.json](https://developer.apple.com/tutorials/data/documentation/speech/speechtranscriber/supportedlocales.json)).
- **[S]** A real macOS 26.5.2 query returned 30 locales including fr-FR, fr-CA, fr-BE, fr-CH ([Logue issue #41](https://github.com/bitwize-ai/Logue/issues/41)). An iOS listing from a blog also includes fr_FR ([Gubarenko](https://antongubarenko.substack.com/p/ios-26-speechanalyzer-guide)).
- **[V]** Install flow ([AssetInventory](https://developer.apple.com/documentation/speech/assetinventory)): create the module with the wanted config → (auto) reserve the locale → `AssetInventory.assetInstallationRequest(supporting: [module])` → `downloadAndInstall()`. The request is `nil` when nothing needs downloading (preinstalled, shared with another app, or earlier config). Models are system-managed, shared between apps, kept across launches and auto-updated; the system may unsubscribe an app from unused assets.
- **[V]** Progress: `AssetInstallationRequest.progress` (a `Progress`) usable for UI (WWDC25 277).
- **[V]** Status without downloading: `AssetInventory.status(forModules:)` returns an `AssetInventory.Status` (cases per [S] 7minai: `.unsupported`, `.supported`, `.downloading`, `.installed`; the enum cases themselves were not confirmed on the Apple page I could read).
- **[V]** Reservation limit: each app has a limited number of locale reservations (`AssetInventory.maximumReservedLocales`, `reservedLocales`, `reserve(locale:)`, `release(reservedLocale:)`). For us (fr-FR, maybe en-US) this is expected to be fine.
- **[V]** The model does not add to app size or app memory (runs outside the app's process), runs entirely on-device; "models need to be fetched" first (WWDC25 277).
- **Model size:** **[S]** "200 MB or more" per locale (swiftcrafted.dev), not from Apple. **[?]** measure fr-FR on device.
- **Offline behaviour:** **[V]** once installed, transcription is fully on-device. **[?]** what `downloadAndInstall()` throws when offline / on cellular-restricted, whether it resumes, and whether the download continues if the app is backgrounded.
- **[?]** Whether the fr-FR asset is already present on a phone whose system language is English (likely not; assume first-use download and design a "downloading model" state).
- **[?]** Whether `supportedLocale(equivalentTo: Locale(identifier: "fr_FR"))` and a `fr-FR` identifier round-trip identically on iOS 27.

## 3. Permissions

- **[V]** `NSMicrophoneUsageDescription` is required for any API that accesses the microphone. [doc](https://developer.apple.com/documentation/bundleresources/information-property-list/nsmicrophoneusagedescription)
- **[V]** `NSSpeechRecognitionUsageDescription` + `SFSpeechRecognizer.requestAuthorization` apply only to `SFSpeechRecognizer`; Apple's note says that process "only applies to" it and that `SpeechAnalyzer` transcriber modules don't send the user's voice to Apple's servers. [Asking permission to use speech recognition](https://developer.apple.com/documentation/speech/asking-permission-to-use-speech-recognition.md). Hence for SpeechAnalyzer only the microphone prompt is expected. Secondary sources disagree (Picovoice and swiftcrafted say to add the speech key too, blakecrosley says not needed); Apple's note wins, but adding the key is harmless. **[?]** confirm no speech-recognition prompt or crash on device.
- **[V]** Prompt timing: on the first microphone request (`AVAudioApplication.requestRecordPermission` / `AVCaptureDevice.requestAccess(for: .audio)`), not at launch. WWDC25 sample checks authorization in `record()` before starting. Denied/restricted: the system will not prompt again; the app must handle `denied` (and restricted by MDM/Screen Time) with an explanatory state. **[?]** exact states on 27 (`AVAudioApplication.recordPermission` values `.undetermined/.denied/.granted`; AVCaptureDevice `.authorizationStatus(for: .audio)` has `.restricted`). Only the capture-device variant was verified in the sample.
- **Deep link to Settings:**
  - iOS: **[V]** `UIApplication.openSettingsURLString` → `UIApplication.shared.open(url)` opens the app's own Settings page. [doc](https://developer.apple.com/documentation/uikit/uiapplication/opensettingsurlstring)
  - macOS: **[S]** `x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone` ([MBS list](https://www.mbsplugins.de/archive/2020-04-05/MacOS_System_Preference_Links/monkeybreadsoftware_blog_xojo), [bvanpeski list for macOS 13+](https://github.com/bvanpeski/SystemPreferences/blob/main/macos_preferencepanes-Ventura.md)) opened with `NSWorkspace.shared.open`. Undocumented by Apple. **[?]** check on macOS 27.

## 4. macOS

- **[V]** Sandboxed app needs `com.apple.security.device.audio-input` (Resource Access → Audio Input; Hardened Runtime). Plus `NSMicrophoneUsageDescription`. [doc](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.audio-input)
- **[V]** The speech assets are system-managed, so no extra entitlement is documented for them. Downloading them needs network access; **[?]** whether the App Sandbox needs `com.apple.security.network.client` for `AssetInventory` downloads (the system downloads, so probably not; verify).
- **[V]** `AVAudioSession` is iOS-only; the WWDC sample guards it with `#if os(iOS)`. Otherwise the pipeline is the same.
- Hermes is already a network client so the network entitlement is likely present; check `Project.swift`/entitlements in the repo before the implementation ticket.

## 5. Swift 6 strict concurrency

- **[V]** `SpeechAnalyzer` is a `final actor`; `SpeechTranscriber`/`DictationTranscriber` conform to `Sendable`; `results` is `Sendable & AsyncSequence`. [pages above]. So holding them from any isolation domain is fine.
- **[V]** The iOS 27 sample notes that it keeps the `AVCaptureSession` in a dedicated actor "to avoid concurrency-related compilation errors" (`AVCaptureSession` is not `Sendable`).
- **[S]** `AVAudioPCMBuffer`, `AVAudioConverter` and the mic tap are the friction: the tap closure runs on a realtime audio thread, so capture only locals (the `AsyncStream.Continuation`, target format, a converter created for the tap) and never touch `@MainActor` state in it. Reported to compile under complete strict concurrency without `@unchecked Sendable` ([Qiita](https://qiita.com/simplememo/items/30c9cb778cc2e614533d), [Swift 6 port of Apple sample](https://github.com/kmt901/SwiftTranscriptionSampleApp)). The converter is not thread-safe, one thread per instance.
- **Suggested shape:** a `DictationEngine` protocol (start/stop, `AsyncStream<DictationEvent>` with `.volatile(String)`, `.final(String)`, `.stateChange`), an actor owning analyzer + audio, and the UI model on `@MainActor` consuming the stream.
- **[?]** Whether the 27 SDK marks `AnalyzerInput`, `AnalyzerInputConverter` and `CaptureInputSequenceProvider` `Sendable`; whether `AsyncStream<AnalyzerInput>.Continuation` can be yielded to from the tap without warnings in Swift 6 mode with our settings. Only a build can tell.

## 6. Linux testability

- **[V by construction]** `Speech`, `AVFoundation` and `AVFAudio` do not exist on Linux, so nothing that imports them compiles or runs there. The same holds for the iOS Simulator for the 27 sample (needs a physical device), and **[S]** hardware mic tests need a device.
- Testable on Linux (protocol level only, in `HermesKit`): the `DictationEngine`/`DictationEvent` protocol, a result-merging reducer (volatile replaced, final appended, audio time-range replacement), the permission/asset state machine (`unknown → needsPermission → denied → needsModel → downloading(progress) → ready`), locale-selection logic (BCP-47 normalisation, fr-FR choice vs system locale), and a scripted fake engine for UI-model tests. The `Speech`-importing adapter must be behind `#if canImport(Speech)`.

## 7. Open points that need a real device (iOS 27, English system, fr-FR speech)

1. `SpeechTranscriber.isAvailable` and `supportedLocales` contain fr-FR on the target iPhone; same for `installedLocales` before any download.
2. First-use `downloadAndInstall()` for fr-FR on an English system: size, time, progress granularity, offline failure type, behaviour when backgrounded.
3. Only the microphone prompt appears (no speech-recognition prompt); denied and restricted states and the Settings round trip (return to app → re-check permission).
4. Quality/latency of fr-FR volatile results with `.progressiveLiveTranscription` vs `DictationTranscriber` fallback; punctuation and French accents.
5. `CaptureInputSequenceProvider` vs manual tap: route changes (headset, Bluetooth), interruptions (calls, Siri), backgrounding, `.playAndRecord` interplay with other audio.
6. Swift 6 build warnings for the 27 types (§5).
7. macOS 27: entitlement set that works in sandbox, Privacy_Microphone deep link, asset download behaviour.
8. What happens when the system removes the model ("unsubscribed from unused assets"): `status(forModules:)` returns to `.supported`? Re-check before each session.

## Sources
- WWDC25 session 277: https://developer.apple.com/videos/play/wwdc2025/277/
- https://developer.apple.com/documentation/speech/speechanalyzer
- https://developer.apple.com/documentation/speech/speechtranscriber
- https://developer.apple.com/documentation/speech/dictationtranscriber
- https://developer.apple.com/documentation/speech/assetinventory
- https://developer.apple.com/documentation/speech/captureinputsequenceprovider
- https://developer.apple.com/documentation/speech/analyzerinputconverter
- https://developer.apple.com/documentation/speech/recognizing-speech-in-live-audio
- https://developer.apple.com/documentation/speech/bringing-advanced-speech-to-text-capabilities-to-your-app
- https://developer.apple.com/documentation/updates/speech
- https://developer.apple.com/documentation/speech/asking-permission-to-use-speech-recognition.md
- https://developer.apple.com/documentation/bundleresources/information-property-list/nsmicrophoneusagedescription
- https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.audio-input
- https://developer.apple.com/documentation/uikit/uiapplication/opensettingsurlstring
- Secondary: 7minai.com/how-to-use-apple-speechanalyzer, swiftcrafted.dev/article/speechanalyzer-speechtranscriber-ios-26-swift, qiita.com/simplememo/items/30c9cb778cc2e614533d, github.com/simplememofast/ios26-speechanalyzer-live-mic, github.com/bitwize-ai/Logue/issues/41
