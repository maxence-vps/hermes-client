# CLAUDE.md

Instructions for Claude Code in this repository.

## Project

Native SwiftUI client (iPhone, iPad and Mac; iOS 27.0 / macOS 27.0) for a self-hosted Hermes Agent instance (OpenAI-compatible API). Personal use only. The work plan lives in the GitHub milestones and issues (M0 to M6).

## Language

Everything in the repository is written in English: code, comments, tests, docs, commit messages, PRs and issues.

## Architecture

- `HermesKit/`: local SPM package holding all the business logic, testable without UI.
  - `HermesAPI`: HTTP client (`URLSession`), SSE parsing (`URLSession.bytes`), Codable models, typed errors. Every path lives in `HermesAPIPaths`:
    - sessions: list, get (`GET /api/sessions/{id}`, for a project's conversations not in the loaded pages), rename (`PATCH`), delete, messages, fork and chat stream under `/api/sessions`;
    - `/health` (unauthenticated, no longer used by "Test connection").
  - `SidecarClient` (paths in `SidecarPaths`): `/status`, `/media/{sha256}`, the Projects routes (`/projects`, `/projects/{id}`, `/projects/{id}/conversations/{conversation_id}`) and the push device routes (`PUT` / `DELETE /devices/{token}`). `Project` / `ProjectRepository` models; sidecar error codes map to `ProjectError`, and to `DeviceError` for devices (`push_not_configured`, `invalid_device_token`), and the scheduled task routes (`GET /scheduled-tasks`, `PATCH` / `DELETE /scheduled-tasks/{id}`, `POST …/pause` and `…/resume`), with the `RecurringTask` / `TaskSchedule` / `TaskRun` models and `ScheduledTaskError` (`push_not_configured`, a `404` without a code for a sidecar too old, `scheduled_task_not_found`, `scheduled_task_rejected` with the instance's message).
  - `HermesChat`: conversation logic. Every conversation is a session stored on the Hermes instance (created, listed, renamed, deleted and continued through `/api/sessions`); the app keeps no copy of the messages.
    - `ConversationBrowser`, `RemoteSessionList`, `RemoteTranscript`: session list, open transcript, sending and live replies. A session created elsewhere (web dashboard, TUI) is forked into an API session on the first message.
    - Transcript activity (`ActivityStep`): tool calls, reasoning and background agents shown in the transcript.
    - `MarkdownParser` (`MarkdownBlocks.swift`): markdown parsing (headings, lists, quotes, rules, tables, code). `LongText`: truncation of very long messages.
    - Search by title (`SessionSearch.swift`), `SessionKind` (icon per session kind).
    - Scheduled Tasks (`ScheduledTasks.swift`, terms in `GLOSSARY.md`): each Run of a Scheduled Task (a cron job of the instance) is a session (`source` `cron`) whose first `user` message is the instance's cron prompt, and answering it forks it. The prompt is hidden (matched on its prefix only), a Run shows as one row (its most recent session, `ScheduledTask.collapsing`), as `.scheduled`, without the ` #<n>` of fork titles, and a notification for a Run opens its latest fork. The Run of a one-off task asked for in a conversation is delivered there by the sidecar, as a user message starting with `[SCHEDULED TASK: <name>]`: the transcript shows it as a banner (`ScheduledTask.deliveredRun`). User forks of normal conversations are left as they are.
    - Recurring Scheduled Tasks (`ScheduledTaskList.swift`, `ScheduleChoice.swift`): `ScheduledTaskList` (`@Observable`, behind the `ScheduledTaskStoring` protocol, only with a sidecar) holds the recurring tasks the sidecar lists, each with its Runs, and whether the sidecar can serve them (`availability`: too old, or without push). The Runs grouped under a task are left out of `ConversationBrowser.recentSessions`, replies to them included, and are in `groupedRunSessions` (search still finds them); the grouping is remembered between launches (`RunGroupingCache`, conversation ids only) so that they never flash in Recents. A reload that fails keeps the last list. `ScheduleChoice` converts between the instance's schedule (cron expression, interval in minutes) and the form's choices (every N minutes or hours, every day at a time, some days of the week, advanced), and words a schedule; a schedule that is not exactly a simple choice reads as advanced, so saving never changes it by accident.
    - Images: `PendingAttachments` for the composer. Hermes does not return the images of stored messages, only `[Image attached at: …/<sha256>/<name>]` markers (`StoredImageMarkers`); `StoredImageLoader` gets them back from the sidecar (`GET {sidecar}/media/{sha256}`) and keeps them in `Caches/Message Images`. Without a sidecar they show as not available.
    - Projects: `ProjectList` (`@Observable`, behind the `ProjectStoring` protocol) holds the sidecar's Projects and which Conversations they contain. It only exists with a sidecar (`ConnectionSettings.sidecarClient(apiKey:)`); without one no project request is made. The sidecar knows Conversations by session id only, so `ConversationBrowser` carries membership itself: a fork joins the original's Project (and the original leaves it), and a deleted session is detached (best effort).
    - `ConnectionSettings` (URL, optional sidecar location, stored in `UserDefaults`, never secrets) and `ConnectionTester` ("Test connection": an authenticated `GET /api/sessions?limit=1` on Hermes, since `/health` ignores the key, and `GET {sidecar}/status` through `SidecarClient` when a sidecar is set). The sidecar (hermes-sidecar, same API key) is a path on the instance URL or a full URL; the app works without one.
    - Push notifications (`PushRegistration.swift`, `AppLinkRouter`): `PushRegistration` (`@Observable`, behind protocols for the permission, the token request and the sidecar) is the Settings > Notifications toggle and the token lifecycle: register on each launch, unregister when off or denied in the system settings, move the token on a token or sidecar change. Its state (toggle, last token and sidecar) is in `UserDefaults`. `AppLink.conversation(id)` comes from a notification's `session_id`; `AppLinkRouter` (one per app) holds the pending link for a window to take and knows which conversation each window shows (no banner for it). `ConversationBrowser.openLinkedSession` fetches a session not loaded yet (cold start).
  - `HermesSecurity`: `SecretStore` protocol and `KeychainSecretStore`, used by the app for the API key. Supports iCloud Keychain sync (`synchronizable`), off by default and not exposed in the UI.
- The app (`App/`: views, navigation, dependency injection in `AppState`) contains UI only: on iPhone a tab bar with two tabs, Conversations and Scheduled (the second only with a sidecar; `docs/adr/0002-tab-bar-for-scheduled-tasks.md`), hidden in a chat; on iPad and Mac a split view whose sidebar starts with a Scheduled Tasks row. `ConversationsView` keeps a path per stack, rebuilt from `ConversationBrowser` (`section`, `openedProjectID`, `openedTaskID`, the open transcript). Scheduled Tasks screens (`ScheduledTasksView.swift`): the list of recurring tasks (name, schedule in words, next run or Paused; its states: sidecar too old, sidecar without push, first load, empty, refresh failed with Retry) and a task's screen (schedule, next run, its Runs most recent first with the start of their reply, read once per Run through `RemoteSessionList.loadReplyPreview`). A task's screen also holds the pause switch, a menu with Modify (`TaskEditView`: name, prompt, and the schedule as four choices; only what changed is sent, `TaskDraft` in HermesKit; the instance's refusal shows under the schedule) and Delete (a confirmation with the number of Runs, then `ConversationBrowser.deleteTask`), and deleting a single Run (`deleteRun`, its forks included). "+" opens a new conversation whose composer holds `ScheduledTask.newTaskDraft` (`RemoteTranscript.suggestedDraft`): the agent creates the task, there is no creation form. They reload when shown, when the app comes back in front, on pull to refresh and when a notification arrives in front (`AppLinkRouter.notificationsReceived`); a Run's notification opens it inside its task. Sidebar (Projects section when a sidecar is set, then Recents: the conversations in no project), project screen (`ProjectView`: an `ArrangementView` with the split style, repositories and conversations, the chat pushed over it) and chat view, floating composer (send on Return, add-to-message sheet with recent photos and camera), markdown rendering, activity view, scroll-to-bottom button, settings sheet, Mac keyboard shortcuts (Command-N for a new conversation, in the open project if any). Widget (`Widget/`, the `HermesWidget` WidgetKit extension embedded in the app): one static widget, New Conversation, that opens `hermes://new-conversation` (`AppLink` in HermesChat); the app handles it with `ConversationBrowser.showNewConversation()`. Push notifications (`PushNotifications.swift`): an `AppDelegate` (`UIApplicationDelegateAdaptor` / `NSApplicationDelegateAdaptor`) receives the token and the notifications and owns the `AppLinkRouter` and the `PushRegistration`, which `HermesApp` puts in the environment; `ConversationsView` takes links in the key (macOS) or active (iOS) window, widget links included. Push is built only with `TUIST_PUSH_NOTIFICATIONS=1`: the app target then gets `App/Hermes-iOS.entitlements` / `App/Hermes-macOS.entitlements` (per SDK, `APS_ENVIRONMENT` = `development` in Debug, `production` in Release) and the Info.plist key `HermesAPSEnvironment`, without which the toggle is hidden. The signing team and the bundle id prefix come from `.env` (see Settings below). The Xcode project is generated by Tuist from `Project.swift`: never commit or edit the `.xcodeproj` / `.xcworkspace`, change the manifest and regenerate instead.
- The API client is built from an explicit configuration (URL + key). No global singleton.

## Settings: nothing specific to an installation in the code

Several people build this app with different setups (their own Apple team and bundle id, with or without push notifications). Every value that differs between them comes from the environment and is listed in `.env.example`. Never write a team id, a bundle id, a Tuist handle, a host name or a key in a tracked file (code, tests, workflows, docs); tests use `https://hermes.example.test` and `dev.example.hermes`.

- **Local**: `cp .env.example .env`, fill it in, `mise run generate`. mise loads `.env`; Tuist reads the `TUIST_*` variables when it generates the project (`Environment` in `Project.swift`), so regenerate after a change. Without `TUIST_BUNDLE_ID_PREFIX`, `mise run generate` stops and says so.
- **GitHub CI**: repository variables with the same names (Settings > Secrets and variables > Actions > Variables): `TUIST_BUNDLE_ID_PREFIX`, `TUIST_DEVELOPMENT_TEAM` (the device preview) and `TUIST_SERVER_FULL_HANDLE` (the previews). `ci.yml` falls back to a neutral bundle id, since it only compiles.
- **Xcode Cloud**: workflow environment variables with the same names (`ci_scripts/ci_post_clone.sh` runs `mise run generate`): at least `TUIST_BUNDLE_ID_PREFIX`, and `TUIST_DEVELOPMENT_TEAM`.
- **Not build settings**: the Hermes URL, the sidecar URL and the API key are typed in the app's Settings; the key stays in the Keychain. They never go in `.env`.
- **Push notifications** (`TUIST_PUSH_NOTIFICATIONS=1`, off by default): needs a team whose App ID has the Push Notifications capability (automatic signing adds it on the first signed build) and a sidecar with its `APNS_*` variables set, whose `APNS_TOPIC` is this app's `TUIST_BUNDLE_ID_PREFIX`. Builds signed ad hoc without a team (the macOS CI builds) cannot carry the entitlement: leave it off there.
- **A new setting**: read it through `Environment` in `Project.swift`, optional unless the project cannot be generated without it, and add it to `.env.example`. A feature that needs one is off without it.

## Conventions

- Swift 6, strict concurrency. `swiftLanguageModes: [.v6]`.
- Concurrency: `async/await`, `AsyncThrowingStream` for streaming, `Sendable` wherever a value crosses an actor boundary.
- Observation: `@Observable`, not `ObservableObject`.
- Tests: Swift Testing (`import Testing`, `@Test`, `#expect`). Network mocked through a custom `URLProtocol`. SSE fixtures stored in files.
- No third-party dependencies. Apple frameworks only.
- No secrets, real URLs or keys in code, tests or fixtures. Use `https://hermes.example.test` in tests.
- POST requests are never retried automatically. Generous timeouts (an agent request can take ~30 min).

## Commands

```sh
# Tooling (Tuist, version pinned in mise.toml)
mise install

# HermesKit package tests (swift test --package-path HermesKit)
mise run test

# Generate the Xcode project, then build the iOS or macOS app
mise run generate
mise run build
mise run build-mac

# App tests on an iOS 27 simulator (set IOS_DESTINATION to pick another simulator)
mise run test-app
```

CI: `.github/workflows/ci.yml` runs the HermesKit tests and builds the app for iOS and macOS on every PR and on `main`, on the `xcode-27` runner (macOS 27 + Xcode 27 preview image). App tests are slow and add little since the business logic lives in HermesKit, so they only run locally via `mise run test-app`.

Xcode Cloud: `ci_scripts/ci_post_clone.sh` (the name and location are imposed by Xcode Cloud, and the file must stay executable) installs the pinned Tuist through mise and generates the project.

Previews: adding `preview-simu`, `preview-ios`, or `preview-macos` to an open PR triggers `.github/workflows/preview-trigger.yml`, which removes the label and dispatches the corresponding preview workflow (`preview-simu.yml` for iOS Simulator, `preview-ios.yml` for ad hoc signed iOS device IPA, or `preview-macos.yml` for ad hoc signed Mac app) to share builds as Tuist Previews. Each preview workflow can also be triggered manually (`workflow_dispatch`).

## Git

- One issue = one branch = one PR. Branch `feat/<m>-<slug>` or `fix/<slug>`.
- Conventional Commits, small and clear.
- Never mark an issue Done unless its acceptance criteria are met and tests are green.

## Open questions

Items tagged `needs-verification` in the issues are assumptions about the Hermes API (health check path, iOS background behavior; see the comments in `HermesAPIPaths`). Do not hard-code these assumptions without verifying them, and keep an abstraction that is easy to adjust.
