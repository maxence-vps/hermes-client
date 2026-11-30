# Voice mode in the background, long tasks and the locked screen

Research for #162 (part of the voice map #144, stage 2). Documentation only: nothing here was run on a device, and no code was built.

Legend: **[doc]** stated by the Apple page linked next to it (read for the iOS 27 / macOS 27 SDK docs). **[repo]** read in the code at `origin/main` (13728b7). **[known]** long-standing iOS behaviour known from earlier SDKs (iOS 26 and before), not found in the pages read for this note: treat as plausible, to confirm. **[device]** cannot be settled from documentation, needs a real device.

## 1. Short answers

1. **Keeping a voice session alive with the screen locked** needs the `audio` entry in `UIBackgroundModes` plus an *active* `AVAudioSession` with a suitable category. The app has neither today **[repo]** (`Project.swift` has no `UIBackgroundModes`; the session is only opened during dictation, then deactivated).
2. **A reply stream of several minutes does not survive iOS suspension by itself** **[repo]**, and an audio session is the only background mode that would keep the process running while the agent works. The sidecar already makes the *turn* survive; only the client's view of it is lost (#143).
3. **Options when the user leaves while the agent works**, cheapest first: sidecar-backed reattach on return (done) → local notification (#24; needs the process alive or a push) → keep the audio session alive and speak (needs `audio` mode, App Review caveat) → Live Activity (needs the app or a push server to update it).
4. **macOS has no Background Modes capability** **[doc]** and no suspension model comparable to iOS; the open items there are App Nap and the window losing focus, both **[device]**.

## 2. iOS background audio

### What the docs say

- `UIBackgroundModes` accepts `audio` (iOS, iPadOS, tvOS, visionOS, watchOS). The Background Modes capability is **not available on macOS** **[doc]**:
  [UIBackgroundModes](https://developer.apple.com/documentation/bundleresources/information-property-list/uibackgroundmodes),
  [Configuring background execution modes](https://developer.apple.com/documentation/xcode/configuring-background-execution-modes).
- With the `audio` mode and a configured audio session, "your app's audio continues when people switch to another app or lock their iOS device". The category `playback` is the one the doc names; it also keeps the app audible when the Ring/Silent switch is on silent. The default session is silenced by a locked device **[doc]**:
  [Configuring your app for media playback](https://developer.apple.com/documentation/avfoundation/configuring-your-app-for-media-playback).
- Activate the session when playback starts, not earlier, so other apps' audio is not cut prematurely **[doc]** (same page).
- Apple says to use background modes sparingly, and to use an alternative when one exists **[doc]** (Configuring background execution modes).

### Microphone and speech output

| Question | Answer | Status |
| --- | --- | --- |
| Does `audio` mode keep the process alive while *speech output* plays with the screen locked? | Yes, for as long as the session is active and audio is playing. | **[doc]** (playback). |
| Does it keep *microphone capture* running while locked (a hands-free loop)? | Expected to, with a `playAndRecord` category, and iOS shows the orange microphone indicator. The pages read do not state it for recording. | **[known]**, confirm on device. |
| Does on-device `SpeechAnalyzer` (what `HermesSpeech` uses) keep transcribing while backgrounded? | Unknown. The transcriber is fed by an `AVAudioEngine` tap, so it should follow the engine, but the speech framework's own background behaviour is not documented in the pages read. | **[device]** |
| Is the process kept alive *between* utterances, while the agent works for minutes and nothing is playing? | Not by the documentation: the app stays running only while its audio session is active and doing audio. A session left active with silence is a known trick, but it is not documented as supported and may be suspended or rejected by review. | **[device]** and review risk, see §2.3. |

Current code **[repo]**: `AppleSpeechTranscriber.openMicrophone` sets `.record` / `.measurement` and activates the session, only `#if os(iOS)`; `closeMicrophone` deactivates it with `.notifyOthersOnDeactivation`. `.record` cannot play speech output, so a voice mode needs a different category (`playAndRecord`, mode `voiceChat` or `spokenAudio` are candidates to evaluate: their exact effects on echo cancellation, Bluetooth routing and ducking are **[device]**).

### 2.1 What a session needs to stay valid

- `UIBackgroundModes` containing `audio`, in the Info.plist generated from `Project.swift` (the manifest, never the `.xcodeproj`, per CLAUDE.md) **[doc]**.
- A category set, then `setActive(true)` when audio starts **[doc]**.
- Starting the session while the app is in the foreground. Starting audio from the background is **[known]** to be rejected for most categories; confirm on device.
- The existing microphone usage string is already in `Project.swift` **[repo]**.

### 2.2 Interruptions

- A system alert such as a phone call interrupts the active session. Apps can opt out of alert interruptions with `setPrefersNoInterruptionsFromSystemAlerts(_:)`. On recent iPads, closing the Smart Folio mutes the built-in microphone in hardware and interrupts the session; `overrideMutedMicrophoneInterruption` disables that behaviour **[doc]**:
  [Handling audio interruptions](https://developer.apple.com/documentation/avfaudio/handling-audio-interruptions).
- **iOS 27 changes the model.** `AVAudioSession` posts lifecycle notifications: `didBecomeActiveNotification`, `didBecomeInactiveNotification` (user info carries an `AVAudioSession.DeactivationContext` whose `source` is `.app` or `.system`, and for the system an `interruptionContext` with a `reason`) and `resumptionRecommendationNotification` (an `AVAudioSession.ResumptionContext` with a `recommendation` such as `shouldResume` / `shouldNotResume`). Apple recommends them for new code because they do not get out of sync when the system cannot deliver an end event **[doc]**.
- On iOS 26 and earlier the legacy `AVAudioSession.interruptionNotification` (`began` / `ended`, with `shouldResume` in the options) applies; it is deprecated from iOS 27 **[doc]**. The app targets iOS 27.0 **[repo]**, so only the lifecycle notifications are needed.
- Design consequence (our choice, not a doc fact): a voice session should treat `didBecomeInactive` with source `.system` as "pause, keep the transcript and the turn", and never as "turn failed". The turn lives on the sidecar.

### 2.3 App Review

- Guideline **2.5.4**: "Multitasking apps may only use background services for their intended purposes: VoIP, audio playback, location, task completion, local notifications, etc." **[doc]**:
  [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/).
- Ad hoc builds are not reviewed. TestFlight **external** testing needs a Beta App Review, which applies the guidelines; internal testing does not **[known]**, confirm in App Store Connect.
- A session that really plays or records the conversation is within the stated purpose. A silent session whose only job is to keep the process alive while a network call runs is the risky pattern **[known]**; it is not a problem for ad hoc builds, and is a reason to prefer notification or Live Activity if the app is ever submitted.

## 3. The network stream of a long agent turn in the background

### What the OS does

- When the app moves to the background, the system suspends it shortly after; `beginBackgroundTask(withName:expirationHandler:)` gives a limited extension to "finish critical tasks", readable through `backgroundTimeRemaining`, and the app is terminated if the task is not ended. The doc gives no duration; roughly 30 s is **[known]**, not documented in the pages read **[doc]**:
  [Extending your app's background execution time](https://developer.apple.com/documentation/uikit/extending-your-app-s-background-execution-time).
- A background `URLSession` is meant for downloads and uploads of files **[doc]** ("Choosing background strategies", [link](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app)); it does not carry an SSE data stream. This matches the hypothesis in #24.
- `BGProcessingTask` and `BGAppRefreshTask` run when the system decides, "such as overnight when the device charges", or for short refreshes **[doc]** (same page). They cannot hold a live stream and are not a fit.
- With an `audio` session active the process is not suspended, so the `URLSession.bytes` stream would keep running **[known]**, with the review caveat of §2.3. Not verified for a stream with no audio running **[device]**.

### What the code does today **[repo]**

- `HermesClient` default timeout is 30 min ("an agent request can take ~30 min"); POSTs are never retried automatically (CLAUDE.md).
- `TurnStreaming` (HermesChat) is the sidecar protocol: `activeStreamStatus(sessionID:)`, `streamChat(...)`, `attachStream(sessionID:)` (buffered events first, then live until `done`). `SidecarClient` conforms. `SidecarSessionSource.streamSessionChat` sends through `sidecar.streamChat`, so with a sidecar every turn runs on the sidecar and survives the app.
- PR #143 (read from its description) records the real iPhone failure: on suspension the reply stream ends with `URLError -1005 networkConnectionLost` at resume, after the sidecar answered `200`; under the Xcode debugger it does **not** reproduce, so background tests must run on a device without a debugger. `RemoteTranscript.follow` now asks `/stream/status` (3 tries: now, +1 s, +3 s), reattaches to a running turn (the sidecar replays from the start, there is no `Last-Event-ID`), or reloads the stored messages for an ended turn; at most 5 reattachments per reply. `resumeAfterForeground()` runs when the scene becomes active.
- Issue #126 (sidecar stream proxy and attach) is the client side of that. Issue #24 (local notification when a long reply ends) is still open and unverified: its tasks are to check iOS suspension and, if unworkable, keep macOS only, otherwise use `UNUserNotificationCenter`.
- No `UIBackgroundModes`, no `beginBackgroundTask`, no `UNUserNotificationCenter` and no ActivityKit usage in the repo **[repo]** (grep on `origin/main`).
- Without a sidecar the turn is a single `POST` held by the app: if iOS suspends it, the turn is lost on the client side and the server's behaviour on disconnect is not known from this repo.

### Consequence for voice

A voice turn has the same shape as a text turn: the agent's work lives on the sidecar. What the app loses in the background is (a) the live deltas, which `attachStream` restores on return, and (b) the ability to *notice* the end of the turn and speak or notify. Item (b) is the only real gap, and it needs one of the options below.

## 4. Options when the user leaves while the agent is working

| Option | What it takes | Cost and limits | Status |
| --- | --- | --- | --- |
| **A. Reattach on return** (today) | Nothing new | The reply is read when the user comes back; no cue while away. | Done, #143 |
| **B. Audible cue / keep talking** | `audio` in `UIBackgroundModes`, `playAndRecord` or `playback` session active, a live stream or a timer that can still run | Battery; microphone indicator if recording; interruptions (§2.2); review guideline 2.5.4 (§2.3); a silent keep-alive is unsupported. The process must still be awake to notice the end of the turn. | **[doc]** for the modes; the keep-alive between utterances is **[device]** |
| **C. Local notification** | `UNUserNotificationCenter` authorization and a post when the turn ends | Only works if the app is running when the turn ends. Alone it does not solve suspension, so it pairs with B or with a short `beginBackgroundTask` window. | Mechanism **[doc]** (listed as a permitted purpose in 2.5.4); end-of-turn detection in the background **[device]** |
| **D. Remote push (APNs) from the sidecar** | An APNs key, a device-token registration endpoint on the sidecar, the push entitlement, and a sidecar that sends on turn end | The one option that works with the app fully suspended or killed. New server work and a secret to store; a personal app can use one key. Not researched in depth here. | Needs its own research ticket |
| **E. Live Activity** | `NSSupportsLiveActivities`, an ActivityKit `ActivityAttributes`, UI in the existing `HermesWidget` extension, started from the foreground | Max 8 h active, then up to 4 h more on the Lock Screen; the activity cannot use the network; it is updated by the app or by ActivityKit push, so while the app is suspended the update path is D again (ActivityKit push token, `pushType: .token`). Users can disable Live Activities per app. A Live Activity is a display, not a way to keep the app running. | **[doc]**: [Displaying live data with Live Activities](https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities) |

Reading the table: B is the only option that keeps the *app* going and the only one that can speak. C, E and any real "app suspended" case end up needing D. For a personal app on ad hoc / TestFlight builds, D plus C-style visible notification is the most robust and review-neutral; B is the cheapest to try first because it is one plist key and a session category, and it is exactly what a voice mode needs while the conversation is going on.

## 5. macOS

- The Background Modes capability does not exist on macOS, and AVFoundation's doc says macOS "primarily leaves control to an app" for audio, with no OS-managed audio session like iOS **[doc]** (media playback page). The repo already compiles the `AVAudioSession` calls only under `#if os(iOS)` **[repo]**.
- A Mac app is not suspended when its window loses focus or is covered, so a window that loses focus keeps its `URLSession` stream and its audio engine **[known]**.
- Caveats, all **[device]**: App Nap throttling of a fully hidden or minimised window; sleep of the Mac or the display; the system microphone indicator and microphone permission persistence while unfocused; whether the Mac's lid-closed state stops the stream. `ProcessInfo.beginActivity(options:reason:)` is the usual way to opt out of App Nap and is **[known]**, not read here.
- Live Activities exist on the Mac (shown in the menu bar) **[doc]** (same Live Activities page); local notifications work as on iOS.

## 6. What works where

`Y` yes, `N` no, `?` needs a real device, `n/a` not applicable. Basis in brackets.

| Capability | iPhone | iPad | Mac |
| --- | --- | --- | --- |
| `UIBackgroundModes` audio available | Y [doc] | Y [doc] | N, no capability [doc] |
| Speech output continues with screen locked / window unfocused | Y with `audio` mode and active session [doc] | Y, same [doc] | Y, no suspension [known] |
| Microphone capture continues in background | ? likely with `audio` + record category [known] | ? same | ? [known], permission and indicator to check |
| On-device `SpeechAnalyzer` keeps running in background | ? | ? | ? |
| Silent keep-alive between utterances while agent works | ? and review risk | ? and review risk | n/a, app is not suspended; App Nap ? |
| Raw reply stream (`URLSession.bytes`) survives suspension without audio | N: `-1005` at resume [repo, #143] | N, assumed same [known] | Y [known], App Nap ? |
| Turn survives on the server | Y with sidecar [repo]; ? without | same | same |
| Return to the app resumes the turn | Y [repo, #143] | Y, same code [repo] | Y, same code |
| Interruptions: lifecycle notifications | Y, iOS 27 [doc] | Y, plus Smart Folio mute [doc] | n/a |
| Local notification at turn end | Only if the app runs at that time ? | same | Y while the app runs [known] |
| Remote push at turn end | Y, needs APNs and sidecar work [known] | Y, same | Y [known] |
| Live Activity | Y [doc], updated by app or ActivityKit push | Y [doc] | Y, menu bar [doc] |
| `beginBackgroundTask` extension | Y, short, not documented duration [doc] | Y, same | n/a |
| BackgroundTasks (`BGProcessingTask`, refresh) | Y, system-scheduled, not for live streams [doc] | same | n/a |

## 7. Unverified points that need a real device

Test on a device **without the debugger attached** (#143 showed that the debugger changes the result), ad hoc build, screen locked.

1. With `audio` mode and a `playAndRecord` session, does microphone capture and `SpeechAnalyzer` keep running with the screen locked, and for how long?
2. During a 3 to 5 minute agent turn with no audio playing, is the process suspended? Does an active-but-silent session keep the stream open? Does iOS 27 end the session after some time?
3. Can playback be started from the background (to speak the answer when the turn ends) if the session was started in the foreground and is still active? And if it was deactivated?
4. Phone call, Siri, alarm and Smart Folio interruptions: which `DeactivationContext.interruptionContext.reason` values arrive, and does `resumptionRecommendationNotification` come reliably?
5. Bluetooth headphones and CarPlay routing with the chosen category and mode.
6. Mac: stream and audio engine with the window hidden for 5 min, with display sleep, with App Nap; microphone indicator behaviour.
7. Without a sidecar: what Hermes does with a turn when the client disconnects (server-side question).
8. TestFlight: Beta App Review outcome for an `audio` mode used by a voice mode that also records.

## 8. Suggested next steps (for the map, not decided here)

- Stage 2 prototype on a device: add `audio` to `UIBackgroundModes` and a voice session that is only active while a conversation is live; run checklist items 1 to 4.
- Open a research ticket for APNs from the sidecar (option D), since it is what makes C and E work with a suspended app.
- Close or re-scope #24 with these facts: its "iOS not feasible" branch is true for the raw stream, but a notification is feasible through D.
- Keep the voice session state machine independent of the turn: system interruption pauses voice, never fails the turn.
