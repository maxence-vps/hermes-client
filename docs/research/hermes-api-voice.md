# Hermes API facts for the voice mode

Research ticket #161, part of the voice map #144 (stage 2). Findings only: no code changed, nothing on the instance was changed.

## Method and legend

- **Docs**: https://hermes-agent.nousresearch.com/docs/user-guide/features/api-server (called *API doc* below) and https://hermes-agent.nousresearch.com/docs/developer-guide/programmatic-integration (called *integration doc*).
- **Server source** (read-only, on the instance VM): `/opt/hermes/gateway/platforms/api_server.py` (*api_server.py*) and `api_server_runs.py` (*runs*). Line numbers are those of the instance's installed version.
- **Sidecar source** (read-only): `hermes-sidecar` repo, `src/stream.rs`, `src/hermes.rs`, `README.md`.
- **Client**: this repo at `13728b7`.
- **Verified** = stated by the docs or read in the server/client code. **Not verified live** = no request was sent to the running gateway (a key would be needed and every interesting route is a POST that changes state). Nothing below was observed on the wire.

## 1. Cancelling a streaming turn

| Question | Answer | Source |
| --- | --- | --- |
| Is there a cancel endpoint? | Yes: `POST /v1/runs/{run_id}/stop`. Returns at once with `{"run_id", "status": "stopping"}`; the run asks the agent to stop at the next safe interruption point, stays `stopping` until the executor work exits, then settles as `cancelled`. Verified (docs and code). | API doc, section "POST /v1/runs/{run_id}/stop"; `runs` `_handle_stop_run` (line 1508; it calls `request_hard_interrupt` at 1534 and reaps this run's background processes) |
| Does it work for a session-chat stream? | Yes by design: the session stream registers a `run_id` and the docs say the run routes `events`, `stop`, `steer`, `approval` answer for runs "started via `/api/sessions/{id}/chat/stream`". Verified in docs and code; **not verified live**. | API doc, "Multi-profile routing"; `api_server.py` 3078-3150 (`run_id = f"run_{uuid…}"`, `_set_run_status(run_id, …)`) |
| Where does the client get the `run_id`? | Every SSE event of the stream carries `run_id`, `session_id`, `seq`, `ts` in its JSON payload (`_SessionEventQueue.payload`). Verified. **The client ignores it today**: `SessionChatEvent` keeps no ids. | `api_server.py` 972-990; `HermesKit/Sources/HermesAPI/SessionChat.swift` (event enum and `init?(_ frame:)`) |
| Is closing the connection a cancel? | Yes, on a direct Hermes connection. On a disconnect or a cancelled handler, Hermes calls `agent.interrupt(...)` ("SSE client disconnected" / "SSE task cancelled") and waits for the run to exit. Verified in code. | `api_server.py` 3194-3202 and `_drain_session_stream_task_on_disconnect` 3220-3234 |
| Is there a cancel *event* the client sends over the stream? | No. SSE is one-way; cancel is the separate POST above or the disconnect. Not documented otherwise. | n/a |
| What happens to tools already started? | The agent is hard-interrupted at the next safe point (so a tool in flight may finish or be cut, not documented per tool). On `/stop`, background processes **this run** started are reaped; processes a finished turn left running are not touched (ownership cleared when the turn ends). Verified in code. | `runs` 1530-1538; `api_server.py` 573-586 (`_clear_turn_process_ownership`) |
| What happens to the stored session? | The run ends `cancelled` with `interrupted: true`, `turn_exit_reason: interrupted_by_user`. The stream still emits `assistant.completed` then `run.cancelled` (code: `terminal_run_status`, interrupted maps to cancelled) and `done`. The code builds the turn's messages from the result (`_turn_transcript_messages`). **Whether a partial reply and tool calls of an interrupted turn are written into `GET /api/sessions/{id}/messages` is not documented and not checked.** | integration doc, "Terminal run status"; `api_server.py` 3150-3170 |
| Does the repo's sidecar change this? | **Yes, decisively.** The app streams through the sidecar (`SidecarSessionSource.streamSessionChat` → `SidecarClient.streamChat`). The sidecar's relay task reads Hermes to `done` and keeps the turn alive when the client disconnects, so **closing the connection (cancelling the Swift task) cancels nothing**: it "only stops listening". The sidecar has no stop route (routes: status, media, projects, `chat/stream`, `stream`, `stream/status`). | `hermes-sidecar/src/stream.rs` 1-8, 62-70; `README.md` 44-46 and 114-123; `SidecarClient.swift` doc of `streamChat`/`attachStream`; `HermesAPIPaths.swift`; `SidecarPaths` in `SidecarClient.swift` |

Also verified: `POST /v1/runs/{run_id}/stop` needs the same bearer key; a run id of another profile answers 404 (API doc, "Multi-profile routing"). With the canonical session authority active, stop goes through `stop_run` (`runs` 1515-1523); a run unknown after a restart answers `409 unknown_execution` (API doc, resolve-unknown section). A stop on a run that is no longer active answers `409 run_not_active` (`runs` 1527-1530).

**Not verified**: that `/v1/runs/{id}/stop` is reachable from the iOS app. The app's `ConnectionSettings` points at the instance URL, with the sidecar as a path under it; the reverse proxy may or may not forward `/v1/runs/*`. The repo has no client code for `/v1/*`.

## 2. A spoken reply style, per request or per session

| Option | Answer | Source |
| --- | --- | --- |
| Request field on the session chat stream | Yes: `instructions` or `system_message` (string; `system_message` wins when both are set) in the body of `POST /api/sessions/{id}/chat` and `/chat/stream`. It becomes `ephemeral_system_prompt` of that run. A non-string gives `400 invalid_system_message`. Verified in code. The API doc documents `instructions` for `/v1/responses` and `/v1/runs`, and `system` messages for chat completions; it does not name the field for session chat (the field name there comes from the code). | `api_server.py` 2821-2824 and 2855 |
| Does it pollute the stored conversation? | It is "injected at API-call time only, never cached" and layered **on top of** the core system prompt (tools, memory and skills stay). The ephemeral prompt is not in the message list the endpoint stores. The code comment says so; I did not read `GET .../messages` after a turn to confirm that it never appears. Verified in code (comment), **stored-transcript effect not verified live**. | `agent/system_prompt.py` 806; `agent/chat_completion_helpers.py` 2096-2097; API doc "System Prompt Handling" |
| Per session | The session row has a `system_prompt` column, and `POST /api/sessions` accepts a `system_prompt` string when creating a session (`invalid_system_prompt` otherwise). Fork copies it. Verified in code. Whether it is changed later by PATCH is not documented (docs list only title and `end_reason`). That one **is** part of the session, so it is stored and would show in the session metadata (`has_system_prompt`). | `api_server.py` 148, 2457, 2597-2619, 2779 |
| Through the sidecar | The sidecar forwards the request body to Hermes as it is ("forwards the whole object, other fields included"; it only checks that `message` exists), so an `instructions` field would pass. **Not verified by a request.** The client's `SessionChatRequest` encodes only `message`: a field has to be added. | `hermes-sidecar/src/stream.rs` 46-58; `SessionChat.swift` `SessionChatRequest` |
| Skill or profile | Profiles exist (separate config, memory, skills, own key, own port or `/p/<profile>/` prefix; API doc "Multi-User Setup with Profiles"). `GET /v1/skills` lists skills. The docs do not describe attaching a skill to one request. A profile or `SOUL.md` is a per-instance, not per-request, style. Not documented for per-request skills. | API doc, "Skills and toolsets discovery", "Multi-User Setup with Profiles" |
| Per-request model | `model`, `provider`, `model_options` (reasoning effort, service tier) are accepted on the session chat endpoints. Useful for a faster model for voice; a session `/model` override wins over the request. | API doc, "Per-request model selection" |

Not documented: any server-side "plain text / no markdown" option, and any server-side text-to-speech on the API server. The model has to be told in the instruction; the client has to strip markdown as a fallback.

## 3. Stream events a speaking client needs

Events of `POST /api/sessions/{id}/chat/stream`, read from the handler (`api_server.py` 3078-3205) and the doc table (API doc, "Sessions API"):

| Event | Payload (verified in code) | Client today |
| --- | --- | --- |
| `run.queued` | n/a here | `.queued` |
| `run.started` | `user_message`, `runtime` | ignored |
| `message.started` | `message {id, role}` | ignored |
| `assistant.delta` | `message_id`, `delta` | `.delta` |
| `assistant.commentary` | `message_id`, `text`, `already_streamed`; mid-turn text, never part of `assistant.completed` (API doc) | **ignored** (not in `SessionChatEvent`) |
| `tool.started` / `tool.completed` / `tool.failed` | `message_id`, `tool_name`, `preview`, `args` | `.toolStarted` / `.toolFinished` |
| `tool.progress` | reasoning, as `tool_name: "_thinking"`, `delta` | `.thinking` |
| `approval.request` | see below | **ignored** |
| `assistant.completed` | `content`, `session_id`, flags, `runtime` | `.completed` |
| `run.completed` / `run.failed` / `run.cancelled` | `messages`, `usage`, flags (`interrupted`, `pending_steer`, `error`) | `run.failed` only → `.failed`; completed and cancelled ignored |
| `error` | `message` | `.failed` |
| `done` | `{}` | `.finished` |
| `: keepalive` comment | every 10 s with no event (`CHAT_COMPLETIONS_SSE_KEEPALIVE_SECONDS = 10.0`, line 189) | skipped by `SessionEventParser` |

For speech: deltas are plain text pieces and `assistant.completed.content` holds the final reply. A turn can finish `cancelled` or `failed` after an `assistant.completed` frame; the API doc says an assistant finalization frame is "not itself proof of successful execution", so the client has to read `run.*` for the status. The client maps `done` to "finished" and does not read the `run.*` status of a completed or cancelled turn.

### Approvals in the middle of a turn

- **What happens.** When a tool needs approval (dangerous command, MCP trust gate, protected instruction file), the run parks in `waiting_for_approval`, and the session stream gets an `approval.request` event: the redacted `command`/`description`, `run_id`, `message_id`, `choices` (`once`, `session`, `always`, `deny`; reduced to `once`, `deny` when smart-denied or session approval is not allowed). Verified. `api_server.py` 83-100, 3208-3218; API doc, "POST /v1/runs/{run_id}/clarify" (MCP consent).
- **Can a voice client answer?** Yes, in principle: `POST /v1/runs/{run_id}/approval` with `{"choice": "once"|"session"|"always"|"deny"}`; `request_id` optional in the legacy path. With the canonical session authority, the body must be exactly `{"request_id": <prompt_id>, "execution_generation": n, "choice": …}` taken from `GET /v1/runs/{id}` `pending_controls` (API doc). Errors: `409 approval_not_active`/`approval_not_pending` when nothing waits. Verified in code (`runs` 1358-1420) and docs. Which of the two modes this instance runs was not checked. **Not verified live.**
- **If nobody answers.** The wait is bounded by `approvals.timeout`, default 300 s (`tools/approval_context.py` `_get_approval_timeout`); on timeout the tool is blocked with "Command timed out without user response" (`tools/approval.py` 939). The agent inactivity clock is not charged during approval prompts (`config.yaml` line 338 comment, read on the VM). Verified in code.
- **Related: `clarify`.** The agent can also ask a question: `POST /v1/runs/{run_id}/clarify` with `request_id`, `execution_generation`, `answer` (API doc). Whether the session stream emits a clarify event is not documented in the page; not checked.
- **Steering** while a turn runs: `POST /v1/runs/{run_id}/steer` is accepted only while the run is `running` (integration doc); an undelivered steer comes back as `pending_steer` on the terminal event. Not used by the client.
- **`permission_denied`** from the ticket: a **409** from the API server when a request names a session another surface owns (CLI, TUI, dashboard, messaging) (API doc, `POST /v1/runs` section: "refused with HTTP 409 and error code `permission_denied` before any admission"). It is not an approval event. The client already models it: `RemoteSession.acceptsAPIMessages` (`SessionList.swift` ~44) and fork before sending. So a voice session must be an `api_server` session, or a fork.
- **Client today.** `approval.request` is dropped by `SessionChatEvent.init?` (`default: return nil`), and the app has no code for `/v1/*`. Through the sidecar, a turn that waits for approval looks like a silent stream (only keepalive lines) until the approval timeout; no UI tells the user. This is an inference from the code, not observed.

## 4. Long turns, dropped streams, and what voice can reuse

- **Turn length.** No fixed limit in the docs. Limits found: `agent.max_turns` 500 here (iteration budget; exhausted → a wrap-up answer with `finish_reason: "length"` on chat completions; `config.yaml` 1089); `agent.gateway_timeout` is an **inactivity** timeout (commented in this instance, default described as 1800 s, 0 = unlimited; the agent may run indefinitely while active) (`config.yaml` 1090-1094); `gateway.api_server.max_concurrent_runs` 10, then `429` (API doc, "Concurrent-run cap"; set in `config.yaml`). The sidecar assumes turns up to ~30 minutes (`hermes.rs` 9, 152) and gives up on a turn after 30 minutes without bytes (`stream.rs` 43, `IDLE_TIMEOUT`); keepalives every 10 s should keep that from firing during silent tool calls (inference).
- **Dropped stream (#143, #126).** Verified in this repo:
  - `HermesClient.streamEvents` finishes with `ChatStreamError.interrupted` when the connection drops after a 2xx (iOS suspends the app: `URLError.networkConnectionLost`), and with `.notActive` for the sidecar's `404 stream_not_active` (`HermesClient.swift` 69-153; `ChatStreamError.swift`).
  - `TurnStreaming` (`TurnStreaming.swift`) gives `activeStreamStatus` (`GET {sidecar}/sessions/{id}/stream/status`, `{is_active, message_id, started_at}`), `streamChat`, and `attachStream` (`GET {sidecar}/sessions/{id}/stream`: buffered events, then live ones, until `done`).
  - On `interrupted`, `RemoteTranscript` asks the status; if the turn still runs it resets the reply and attaches again (replay from the start; the events carry no id, so there is no resume point: `SidecarClient.attachStream` doc); if it ended it reloads the stored reply (`RemoteTranscript.swift` ~640-665, 782-790). The sidecar README mentions `Last-Event-ID`, but the client states events carry no id, so replay is complete, not partial.
  - Hermes side: unconsumed run event buffers expire after five minutes (API doc, "Detached results"). That is for `/v1/runs`; the sidecar keeps its own buffer, its retention is not documented here.
- **What voice can reuse.** The whole stream pipeline: the `TurnStreaming` protocol and `SessionChatEvent` deltas as the text source for speech; the reattach logic after a background drop; the stored session as the source of truth (a reply is saved by Hermes when the sidecar lets the turn finish). Voice-specific caveats: (a) after a reattach the replay starts over, so a speaking client must keep track of how much it already spoke (by text length or `seq`; `seq` is in the payload but the client discards it); (b) a turn the user "interrupts" by talking over it keeps running behind the sidecar unless the client also calls `/v1/runs/{run_id}/stop`.

## What this means for talking over the agent and for a spoken style

- **Talking over (barge-in).** Stopping playback is local. Stopping the *agent* needs `POST /v1/runs/{run_id}/stop` with the `run_id` from the first event (`run.started`), because dropping the connection is not a cancel behind the sidecar. Without that call, the turn finishes, is stored, and the next user message queues after it (the sidecar queues turns of one session in order, `README.md` 123). Decide per product: let it finish silently, or stop it. The app needs: capture `run_id`, a client call to `/v1/runs/*` (new, reachable through the same proxy or not: unverified), and handling of `run.cancelled`. What a cancelled turn leaves in the stored transcript is not documented.
- **Spoken style.** Send `instructions` (or `system_message`) on each voice turn, saying: short, spoken sentences, no markdown, no code blocks, no lists. It is ephemeral, so it does not enter the stored conversation, and it keeps the agent's tools. Do not rely on it alone: tool output and long replies can still contain markdown, so the client needs a text cleaner before TTS. The field name for session chat is read from the server code, not from the docs; confirm with one real request when the voice stage is built. A session-level `system_prompt` on create is the alternative, but it persists in the session.
- **Approvals.** A voice client must at least surface `approval.request` (speak it, then take "yes/no") and answer through `/v1/runs/{run_id}/approval`, or the turn silently waits up to 300 s and then the tool is blocked. Which choices to allow by voice (`once`/`deny` only is the safe subset) is a product decision; `always` by voice is risky. Unknown: whether the instance runs the legacy or canonical approval body.
- **Long turns.** Speak `assistant.commentary` and tool activity as short status lines (or stay silent) rather than waiting for `assistant.completed`; that event is ignored by the client today and would have to be added.

## Not documented / still open

1. Whether a cancelled turn stores its partial reply and tool calls in `GET /api/sessions/{id}/messages`.
2. Whether the `/v1/runs/*` routes are reachable from the app (reverse proxy) and which approval mode (legacy or canonical) this instance runs.
3. The field name `instructions`/`system_message` on session chat is not in the docs, only in the server code; and whether the sidecar passes it unchanged was read, not tested.
4. Whether the ephemeral prompt ever shows in the stored transcript (code says no; not checked on a real session).
5. Whether the session stream emits a clarify event.
6. Sidecar buffer retention after a turn ends; `Last-Event-ID` support (README) against the client's "events carry no id".
7. Nothing here was exercised against the running gateway (the endpoints that matter are state-changing POSTs).
