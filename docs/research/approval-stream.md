# Approval through the sidecar stream relay and replay (#188)

Read-only code research. Nothing was run live: no Hermes call, no sidecar call. Every fact below is
from reading code, so "verified" means **verified in code**; "not verified" means the code does not
settle it, or it needs a live run.

Paths: `sidecar/` = `hermes-sidecar/src/`, `gw/` = `/opt/hermes/gateway/platforms/` (gateway checkout on
the VM, no git metadata, so no commit id), `kit/` = `hermes-client/HermesKit/Sources/`.
Background: `docs/research/hermes-api-voice.md` on `origin/research/hermes-api-voice`.

## Short answer

1. `approval.request` is relayed unchanged and stays in the replay buffer, but **only until the turn
   ends**: the buffer is dropped the moment the turn finishes, so nothing is replayed afterwards.
2. **The session stream never carries an `approval.responded`** (or any other resolution event).
   Hermes writes it only to the `/v1/runs/{id}/events` stream, which a session-stream run does not have.
   Allowed, denied and timed out all look the same on the wire: silence, then the turn goes on. A card
   cannot turn into allowed/denied/expired from the stream alone.
3. `stream/status` does not carry the approval, and the sidecar does not know the `run_id`. Both are
   cheap to add; the resolution state is not (see "Options").
4. The 30 min idle timeout cannot fire during a 300 s approval wait: Hermes sends a keepalive every 10 s.

## 1. `approval.request` through `stream.rs`, and the buffer

| Fact | Status | Source |
|---|---|---|
| Hermes emits `approval.request` on the session stream: dict from `_approval_request_event` (redacted `command`/`description`, `choices`, `event`, `run_id`, `timestamp`) plus `message_id`, then `events.enqueue("approval.request", ...)`; `_SessionEventQueue.payload` adds `session_id`, `run_id`, `seq`, `ts` | verified | `gw/api_server.py` 89-100, 3208-3218, 975-992 |
| Hermes parks the run as `waiting_for_approval` with the event under `approval` | verified | `gw/api_server.py` 3216 |
| The sidecar does not inspect events by type except `error`, `run.failed`, `tool.started` (cron), `done`; any other frame, `approval.request` included, goes to `turn.push` as is | verified | `sidecar/stream.rs` 322-339, 373-382 |
| Frames are kept byte for byte; only an `id: N` line is prepended (not for comment frames) | verified | `sidecar/stream.rs` 403-430, 507-526, 658-663 |
| Attach (`GET /sessions/{id}/stream`) replays `events_from(Last-Event-ID or 0)`, then live events | verified | `sidecar/stream.rs` 194-213, 696-725; test 829-857 |
| So a client attaching during the wait gets `approval.request` in the replay, and live frames after | verified (code + unit tests with fake events) | same |
| Retention after the turn ends: **none**. `TurnHandle::drop` marks the log finished and removes the turn from the map; attach then answers `404 stream_not_active`. The log lives only in the `Arc<Turn>` held by followers still reading | verified | `sidecar/stream.rs` 558-563, 619-632, 200-203; test 829-843 (`subscribe` is `None` after drop) |
| Multiple turns per session are possible; `get_turn` (status and attach) returns the **first** one only | verified | `sidecar/stream.rs` 574-579, test 812-827 |
| The log has no size limit and also holds keepalive comment frames (one per 10 s) | verified | `sidecar/stream.rs` 644-647, 373-382; `gw/api_server.py` 189, 3187-3190 |

Consequence: a second device or a reopened conversation can see a pending approval only while the turn
runs. After it ends, the only source is the stored session messages in Hermes (not researched here; the
tool result text of a blocked command is the likely trace, not verified).

## 2. `stream/status` during an approval

| Fact | Status | Source |
|---|---|---|
| Body is `{is_active, message_id, started_at}`. `is_active` is true as long as the turn exists, approval pending or not | verified | `sidecar/stream.rs` 128-175 |
| It carries nothing about approvals and nothing says "waiting" | verified | same |
| `message_id` is read from the first event that has `message_id` or `message.id` | verified | `sidecar/stream.rs` 374-376, 482-505 |
| The app decodes only these three fields | verified | `kit/HermesAPI/SidecarClient.swift` 14-30 |

Could it carry the approval? Yes for the request, no for the resolution (next section). The sidecar
would have to parse `approval.request` in `OutcomeTracker::record` (the same place that already reads
`tool.started`, `stream.rs` 322-339) and store the payload on `Turn` next to `message_id`
(`stream.rs` 635-639). Additive JSON fields, no breaking change for the current decoder.

## 3. `run_id` in the sidecar

| Fact | Status | Source |
|---|---|---|
| Every session-stream event has `run_id` (`setdefault` in `payload`); `run.started` is the first frame (`message.started` follows) | verified | `gw/api_server.py` 986-991, 3132-3136 |
| The sidecar never reads `run_id`. `Turn` holds `log`, `started_at`, `message_id`; `StreamStatusResponse` has no run id | verified | `sidecar/stream.rs` 129-140, 635-639, 482-505 |
| Where it would live: a `RwLock<Option<String>>` on `Turn`, set like `set_message_id` (first value wins) at `stream.rs` 374-376 / 385-387 | design, not code | |
| Sidecar restart: all state is in memory (`StreamRelay` is a `HashMap` behind `Arc<RwLock>`; README: "Turns live in memory, so a restart during a turn loses its notification"). A restart drops the Hermes connection | verified | `sidecar/stream.rs` 558-563; `README.md` 156 |
| Hermes then interrupts the run when its SSE client disconnects (`ConnectionResetError`/`CancelledError` paths call `_drain_session_stream_task_on_disconnect`, "interrupted live run") | verified | `gw/api_server.py` 3194-3202; `sidecar/hermes.rs` 167-170 |
| An approval pending at that moment is withdrawn, not silently kept: `decision["cancelled"]` denies with "approval was withdrawn before the user answered" | verified in code; not verified that the interrupt reaches this path | `/opt/hermes/tools/approval.py` 1114-1118, `approval_gateway_wait.py` 201, 252-260 |

So after a restart there is nothing to re-attach to and likely no pending approval either. A persisted
`run_id` would add nothing for a restart (the run is dead). Hermes keeps the run status in
`_run_statuses` of the gateway process, so `GET /v1/runs/{run_id}` is the place that survives a
*sidecar* restart, as long as the client knew the id (the app, which saw `run.started`, could keep it).

## 4. What follows the approval

| Fact | Status | Source |
|---|---|---|
| `approval.responded` is built by `POST /v1/runs/{id}/approval` via `_mark_run_event`, which sets status back to `running` and writes to `self._run_streams.get(run_id)` **if it exists** | verified | `gw/api_server_runs.py` 1349-1355, 1409 |
| `_run_streams[run_id]` is created only when launching a run through `POST /v1/runs` (`q = self._run_streams[run_id] = _RunStream()`). The session stream path creates a `_SessionEventQueue` and a status entry, no `_RunStream` | verified | `gw/api_server_runs.py` 853; `gw/api_server.py` 3096-3104; no other assignment in `gw/api_server*.py` |
| Hence for a session-stream run, `approval.responded` goes nowhere (`q is None`). It is **not** in the buffer the sidecar replays | verified in code; **not verified live** (it is the most important thing to confirm on a real turn) | |
| Timeout (default 300 s, `approvals.timeout`, clamped to ~1 year): the agent gets "BLOCKED: ... timed out without user response"; **no event** is emitted for the timeout anywhere in `gateway/` or `tools/` (grep for `approval.expired/cancel/timeout/resolved` finds none that is sent to a client) | verified (absence by grep) | `/opt/hermes/tools/approval_context.py` 327-345; `approval.py` 1121-1123; `approval_gateway_wait.py` 164-260 |
| Answer from another surface (dashboard, other device through `/v1/runs/{id}/approval`) behaves like this device: no event on the session stream | verified in code | `gw/api_server_runs.py` 1358-1415 |
| What the stream does show after resolution: the turn continues. `tool.started` is sent by `_tool_progress` when the tool begins (probably before the approval, not verified), and `tool.completed`/`tool.failed` when it ends; a denied or timed-out command returns a BLOCKED result, so its ending is `tool.completed`, or `tool.failed` if the gateway flags `is_error` | partly verified: the mapping at `gw/api_server.py` 3112-3118; whether a BLOCKED result sets `is_error`, and the order of `tool.started` vs `approval.request`, are **not verified** | |
| `approval.request` followed by its resolution in the buffer: the request yes, the resolution only indirectly (later events) | see above | |
| Poll alternative: `GET /v1/runs/{run_id}` returns the run status; while waiting it is `waiting_for_approval` with an `approval` object, and `approval` is removed as soon as status changes | verified | `gw/api_server_runs.py` 312-326, 1249-1253, 1228-1246 |
| `request_id` in the request event: the `responded` event echoes the id the **client** sent; whether the request event itself has a `request_id` was not found in `approval_data` (`command`, `pattern_key(s)`, `description`, `allow_*`, `smart_denied`) | not verified | `/opt/hermes/tools/approval.py` 1096-1106 |
| Correction of the voice note: it says the run routes `events` work for session-stream runs "by design". By code, `GET /v1/runs/{id}/events` waits ~1 s then answers 404 for them (no `_run_streams` entry). `approval`, `status` do work | verified in code; contradicts "docs" claim | `gw/api_server_runs.py` 1270-1275 |

So a card state machine can be: `pending` on `approval.request`; `answered` locally when this device's
POST succeeds (the 200 body of `/v1/runs/{id}/approval` has `choice`, `resolved`); for any other cause
(other device, dashboard, timeout) the client only learns it by a later event in the same turn (any
`tool.completed`/`tool.failed`/`assistant.delta` after the request means "no longer pending", but not
allowed vs denied vs expired), or by `GET /v1/runs/{run_id}`, or on `done`.

## 5. Idle timeout, keepalives and the 300 s wait

| Fact | Status | Source |
|---|---|---|
| Sidecar gives up after 30 min without any bytes from Hermes; it logs an `error` event `hermes_unavailable` and ends the turn as `Failed` | verified | `sidecar/stream.rs` 43-45, 358-372 |
| Hermes writes `: keepalive\n\n` whenever its queue is silent for 10 s (`CHAT_COMPLETIONS_SSE_KEEPALIVE_SECONDS = 10.0`), also during an approval wait | verified | `gw/api_server.py` 189, 3185-3190 |
| Keepalives are bytes, so they reset the sidecar timer; they are framed as events, pushed to the log and relayed (no id added) | verified | `sidecar/stream.rs` 355-382, 508-513 |
| A 300 s approval wait therefore never nears 30 min; even `approvals.timeout` above 30 min would not trip the idle timer while Hermes is alive | verified | |
| The app ignores comment lines | verified | `kit/HermesAPI/SessionChat.swift` 77-78 |
| Today the user sees a silent turn for up to 300 s | inference from the above, not observed | |

## 6. What the app would need (read only, no change made)

Current state:
- `SessionChatEvent` has 9 cases and no approval; `init?(_ frame:)` returns `nil` for unknown names, so
  `approval.request` is dropped (`kit/HermesAPI/SessionChat.swift` 4-22, 106-141, `default: return nil`).
- Events are decoded from `frame.name` and a few JSON fields; `SessionEventFrame` has only `name` and
  `data`, so neither `id:` nor `run_id` is kept (`SessionChat.swift` 29-33, 74-94).
- `HermesClient.streamEvents` yields `SessionChatEvent` values only and ends on `.finished`
  (`kit/HermesAPI/HermesClient.swift` 78-155, 174-196). `SidecarClient.streamChat/attachStream` wrap it
  (`SidecarClient.swift` 140-171).
- `TurnStreaming` returns `AsyncThrowingStream<SessionChatEvent, Error>` and `SidecarStreamStatus` has
  three fields (`kit/HermesChat/TurnStreaming.swift` 6-15; `SidecarClient.swift` 14-30).
- `RemoteTranscript.consume` is an exhaustive `switch` on `SessionChatEvent` (`RemoteTranscript.swift`
  774-814): a new case is a compile error there and in test fakes, which is the safe way.
- Attach: the app never sends `Last-Event-ID`, although the sidecar writes `id:` lines and honours the
  header; the doc comment "The events carry no id" (`SidecarClient.swift` 162) is stale. Every
  re-attach replays from the start and the reply is reset (`RemoteTranscript.swift` 686-691, `resetReply`).
  The replay therefore re-delivers `approval.request` each time: the handling must be idempotent
  (key by `run_id` + event `seq`, both in the payload).

Changes needed, smallest first:
1. `SessionChatEvent`: add `case approvalRequested(ApprovalRequest)` with `runID`, `messageID`,
   `command`, `description`, `choices`, `seq` (decode from `frame.data`; `choices` from the event).
   Optionally `runID` on `run.started` (a `case started(runID:)`) so the id is known before any approval.
2. `RemoteTranscript.consume`: handle the case (state on the reply line or a `pendingApproval`
   property); clear it on the next `toolFinished`/`delta`/`completed`/`finished`, on `resetReply` it
   must be re-derived from the replay, not kept.
3. Answering needs a path from the app to `POST /v1/runs/{run_id}/approval`. The sidecar has no such
   route (its stream router has three routes, `sidecar/stream.rs` 48-53) and `HermesClient` has no
   `/v1` code (voice note). Either the app calls the instance directly, or the sidecar proxies it. Not
   decided here.
4. `SidecarStreamStatus`: add optional `runID`, `pendingApproval` (`Decodable` ignores unknown keys, so
   old apps keep working; the sidecar change is additive too). Update the `TurnStreaming` fakes.
5. Resolution: with no event, either poll `GET /v1/runs/{run_id}` while a card is pending, or accept
   "resolved, outcome unknown" on the next event after the request.

## Options for the sidecar (not implemented)

- A. Do nothing in the sidecar: the app reads `approval.request` and `run_id` from the relayed stream.
  Works for the device that is attached; a device that opens the conversation later gets it from the
  replay (while the turn runs). Resolution is invisible.
- B. Also store `run_id` and the pending request on `Turn`, expose them on `stream/status`; clear the
  pending request when any later non-keepalive event arrives (heuristic) or when the turn ends. No
  Hermes change.
- C. Fix at the source: have the session-stream approval route emit `approval.responded` (and a
  timeout/cancel event) on the `_SessionEventQueue` (`gw/api_server.py` 3208-3218 and
  `gw/api_server_runs.py` 1349-1355). Then the sidecar relays it unchanged and replay is complete.
  This is a Hermes change, outside this repo.

## Not verified (needs a live turn with a dangerous command)

- Real byte sequence: order of `tool.started` and `approval.request`; that no `approval.responded`
  frame arrives on the session stream after `POST /v1/runs/{id}/approval`.
- Result event for a denied or timed-out command (`tool.completed` or `tool.failed`).
- Whether `approval.request` carries a `request_id`; legacy or canonical approval body on this instance.
- That a sidecar restart really interrupts the run and withdraws the pending approval.
- Which Hermes build is deployed: the gateway checkout read has no git metadata.
