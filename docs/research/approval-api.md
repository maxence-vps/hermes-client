# Hermes approval API (research for #187)

Scope: what `hermes-sidecar` must call on Hermes to answer an approval. Source: `/opt/hermes` (running gateway reports version 0.23.5 on `GET /health`) and `/opt/data/config.yaml`. Paths below are relative to `/opt/hermes`. Everything was read from source; **no state-changing call was made and no approval was answered.**

Legend: **V** = verified (read directly in source/config or observed live). **NV** = not verified (inferred, or could not be observed live).

## 1. Which mode does this instance run?

**Canonical session authority. V (source) / NV (live).**

- `gateway/platforms/api_server_runs.py:1369` — `_handle_run_approval` branches on `gateway_runner.session_authority is not None`. If set, it goes to the canonical path (`_respond_authority_run`, :1372); the legacy `{choice, request_id?, all?}` path (:1374-1411) is only reached when there is no authority. V
- `gateway/run_bootstrap.py:959` calls `initialize_gateway_runtime(runner)` unconditionally on startup; `gateway/run_runtime.py:207` builds an authority for the launch profile and re-raises on failure (:208-210); `gateway/session_authority.py:1567` sets `runner.session_authority`. There is no config switch. So any 0.23.5 gateway runs canonical. V
- `/opt/data/config.yaml` has no uncommented `approvals:` block (only commented examples), so `approvals.mode` defaults to `manual` (`tools/approval_context.py:307-323`, `_VALID_MODES` at :276), timeout default 300 s (`:327-335`). Only `gateway.api_server.max_concurrent_runs: 10` and `history_tool_output_max_chars: 0` are set (config.yaml ~1313). V
- Live confirmation (`GET /v1/capabilities` → `features.run_unknown_resolution` is `true` exactly when an authority exists, `api_server.py:2365`) **NV**: `/health` answers 200 unauthenticated, but `/v1/capabilities` needs the `API_SERVER_KEY`, which is not available to this task (the key shown in `projects/dokploy-hermes-setup.md` is a placeholder and returned 401). Sidecar should read `features.run_unknown_resolution` at startup to confirm.

Consequence: the sidecar must send the **canonical body**, taken from `GET /v1/runs/{id}` → `pending_controls`.

## 2. Request / response bodies, status and error codes

### Request (canonical) — `POST /v1/runs/{run_id}/approval` V
`api_server_authority_runs.py:115-135` (`respond_run`):
```json
{"request_id": "<prompt_id>", "execution_generation": 3, "choice": "once"}
```
- Key set must be **exactly** these three (`set(body) != {...}` → `invalid_params`, :123-124). No extra keys (so no `all`/`resolve_all`, no aliases field).
- `execution_generation` must be a real int (not bool/str) equal to the run's current generation (:125).
- `request_id` = the prompt's `prompt_id` (`session_pending_controls.py:22,28`).
- `choice` must be in that prompt's own `choices` list (`session_pending_controls.py:106`). The legacy alias map (`approve`/`approved`/`allow` → `once`, `tools/approval.py:900`) is **not** applied in canonical mode; `"approve"` → `invalid_params`.
- Auth: API key bearer + `_check_run_auth(permission="approve")` (`api_server_runs.py:1229-1231`); a room-grant token may only send `once`/`deny` (:1370-1371, 400 `Room approvals require once or deny`).

### Success (HTTP 200) V
`api_server_runs.py:1418` merges `run_id` into `respond`'s dict (`session_pending_controls.py:76-112`):
```json
{"run_id":"run_…","status":"resolved","prompt_id":"…"}
```
`status` is `"resolved"` when this call settled it, or `"already_resolved"` (also 200!) when the prompt left the table between the pre-check and the respond (:80-81, :111-112). Treat both as success; `already_resolved` means someone else (or timeout) settled it. Note: the legacy `hermes.run.approval_response` object (`api_server_runs.py:1410-1412`) is **not** returned in canonical mode.

### Errors V
Error envelope = OpenAI-style `{"error":{"message":…,"type":…,"code":…}}`. Canonical refusals go through `store_error_response` (`api_server_authority_runs.py:22-34`): body `message` and `code` are both the refusal reason; status from `_STORE_ERROR_STATUS` (:18-19: `invalid_params`→400, `runtime_draining`/`storage_unavailable`/`chain_moved`→503 with `Retry-After: 1`), **everything else → 409**.

| Case | HTTP | code | Source |
|---|---|---|---|
| Missing/bad bearer key | 401 | `gateway_auth_failed` | observed live on `/v1/capabilities` (same auth), V |
| Run id unknown / not owned by caller | 404 | `run_not_found` | `api_server_runs.py:252-253, 1240-1247` |
| Body not JSON | 400 | (message `Invalid JSON`) | :1366-1367 |
| Wrong key set / wrong types / choice not in prompt's choices / prompt is clarify not approval | 400 | `invalid_params` | authority_runs :123-124; pending_controls :83-84, :106-107 |
| `execution_generation` stale or run not `started` | 409 | `stale_generation` | authority_runs :125-126 |
| `request_id` not in current prompts (already answered, timed out, never existed, or ended) | 409 | `approval_not_pending` | authority_runs :132-133 |
| Prompt vanished in the race window | 200 | body `status:"already_resolved"` | pending_controls :80-81 |
| Store failure / draining | 503 | `storage_unavailable` / `runtime_draining` | :18-19 |
| Room grant with non once/deny | 400 | (message only) | api_server_runs.py:1371 |

Legacy-only codes (`approval_not_active` 409, `invalid_approval_choice` 400, `invalid_approval_request` 400, `invalid_approval_scope`, `approval_request_required`, 500 on resolver exception) exist at `api_server_runs.py:1384-1407` but are **unreachable in canonical mode**. The sidecar must not depend on them. V

### Run id after a gateway restart V (code) / NV (live)
`run_projection` reads the durable admission store (`api_server_authority_runs.py:52-100`, via `_durable_run_status`, `api_server_runs.py:460-469`). A run that was `started` when the process died is recovered by `admissions.recover` at boot (`session_authority.py:1547`); a run id that no longer resolves is 404 `run_not_found`; a run that is no longer `started` yields 409 `stale_generation` (new epoch/generation) or `approval_not_pending`. Either way the pending in-memory prompt is gone (the approval queue `_gateway_queues` is process memory, `tools/approval.py:123`), so after a restart the answer is always a 404/409, never a success. Exact code for a given restart sequence was not exercised live. NV.

## 3. Choices and what they do

### Which `choices` appear
Canonical prompt (`session_pending_controls.py:19-39`), V:
- Base `["once","deny"]`; `session` added if `allow_session` (default true) and not `smart_denied`; `always` added if `allow_permanent` (default true) and not `smart_denied`. Order in the list is therefore `once, deny, session, always`.
- If the prompt carries an `edit` proposal (ACP editor diff): forced to `["once","deny"]` (:33-35).
- Legacy/SSE event builder `_approval_event_choices` (`api_server.py:83-86`) orders `once, session, always, deny` and reduces to `["once","deny"]` on `smart_denied` or `not allow_session`. Different order, same sets. In canonical mode the SSE event is built from the prompt by `session_api_turn.py:305-310`, and carries `allow_session = 'session' in choices`.

Reduced when (`tools/approval.py:1029-1041, 1106-1112`), V:
- smart-denied (guardian LLM denied, owner may still override once): `once, deny` only.
- "manual-only" classes or incomplete scan (`one_shot`): `allow_session=false, allow_permanent=false` → `once, deny`.
- Protected instruction-file writes (`tools/file_tools_write_guards.py:~300-310`): both false → `once, deny`.
- ACP editor diffs: both false (`gateway/session_local_editor.py:44-48`).
- MCP elicitation: `allow_session`/`allow_permanent` = `scoped` (only true if a remember key exists, `tools/approval_prompt.py:~340`) → usually `once, deny`.
- Even if a client sends `session`/`always` for a one-shot prompt, Hermes grants it as once (`tools/approval.py:1066-1069`) — but canonical mode already rejects it as not in `choices`.

The card should render **exactly** the buttons in `choices`, never a fixed set.

### Semantics V
- `once`: allows this one call; persists nothing (`tools/approval.py:504-508`).
- `deny`: hard halt; agent gets a BLOCKED result and is told not to retry (`:1115-1117`, `_STOP_COMMAND`).
- `session`: `approve_session(session_key, pattern_key)` for each pattern key (`:319-322, 504-511`). In-memory only (`_session_approved`), per session (and per profile for profile-routed children, `_session_grant_key` :442). Lost on gateway restart and cleared by `clear_session` (:355-364). Undo: no API; ends with the session / restart.
- `always`: also `approve_permanent(key)` and writes the pattern keys into `command_allowlist` in the profile `config.yaml` via `save_config` (`:490-493, 511-520, 573-600`). Persistent across restarts. Undo: **manual only** — delete the entry from `command_allowlist` in config.yaml (docstring :587; the file is re-synced on every check, :425). There is no API to revoke. **The app should show a warning/confirm on `always`.**
- Silence is never consent: timeout (default 300 s, `approvals.timeout`) → BLOCKED (`:1113-1114`). Prompt `timeout_s` is included in the prompt (`session_pending_controls.py:36-37`).

## 4. Several approvals in one run? `all` / `resolve_all` / `request_id`

- Yes. Pending approvals are a FIFO list per session key (`tools/approval.py:123`, `approval_gateway_wait.py:203-205`), so parallel tool calls can each park one prompt; `pending_controls` is a tuple of all of them (`session_pending_controls.py:63-74`, exposed in `GET /v1/runs/{id}`, `api_server_authority_runs.py:90-96`). V
- Identical concurrent approvals (same command and pattern keys) are coalesced: followers adopt the leader's `session`/`always`/`deny`/timeout; a `once` covers only the leader and the followers get ONE fresh prompt (`approval_gateway_wait.py:173-177, 207-210`). V
- Canonical mode: every answer targets exactly one prompt by `request_id`, resolved with `resolve_gateway_approval(route, choice, request_id=prompt_id)` — "an exact request ID can never consume the next FIFO approval" (`session_pending_controls.py:108-110`). `all`/`resolve_all` are **not accepted** (extra key → 400 `invalid_params`). Approve-all must be N calls. V
- Legacy only (not used here): no `request_id` → oldest FIFO; `all`/`resolve_all` → every pending; unknown `request_id` → 0 resolved → 409 `approval_not_pending` (`tools/approval.py:149-205`; `api_server_runs.py:1381-1408`). V

## 5. Look-alike prompts the same card must handle or ignore

All V.
- `approval` kind covers more than shell commands: terminal command guard (`approval.py:1106`), execute_code (`:~1498-1545`), protected instruction-file writes (`file_tools_write_guards.py:310`, `pattern_key: protected_instruction_file`), MCP elicitation/consent (`approval_prompt.py:338-343`, `pattern_key: mcp_elicitation`, where `command` holds the MCP message text), ACP editor diffs (`session_local_editor.py:44-50`, has an `edit` object, `command` = `Edit <path>`). All share one queue and the same endpoint, so one approval card handles them all; the card should treat `command`/`description` as free text, not always a shell command, and handle an optional `edit` object (or fall back to showing `command`).
- `clarify`: separate kind. Shows as `kind:"clarify"` in `pending_controls` with `question`, `choices` (free strings, may be empty), `multi_select`, `timeout_s` (`session_pending_controls.py:41-52`), SSE event `clarify.request` / `clarify.settled`. Answered via `POST /v1/runs/{id}/clarify` with exact body `{request_id, execution_generation, answer}` (`api_server_runs.py:1423-1432`, `api_server_authority_runs.py:122`). Sending a clarify prompt id to `/approval` → 400 `invalid_params` (`session_pending_controls.py:83-84`). The card must filter `pending_controls` on `kind`. `status` becomes `waiting_for_approval` only when an `approval`-kind prompt exists, not for clarify alone (`api_server_authority_runs.py:94-95`).
- Secret/sudo prompts "remain native; no response is published or journaled" (`session_pending_controls.py:3-4`): never visible to the API client. Do not try to answer them.
- Settle events: `approval.settled` / `clarify.settled` fire when a prompt leaves (answered anywhere, timed out, run ended) (`session_pending_controls.py:72-73`, `session_api_turn.py:377`). The card should dismiss on those (or when it disappears from `pending_controls`).

## 6. Is the `approval.request` payload enough for a card? What's redacted?

- **Command and description only.** Canonical prompt in `pending_controls` (V, `session_pending_controls.py:28-37`): `kind, prompt_id, execution_generation, command, description, choices` plus optional `edit`, `timeout_s`. **No `pattern_key`, `pattern_keys`, risk level or severity** — the internal `pattern_key(s)` exist on the raw approval data (`approval.py:1096-1100`) but are dropped when the prompt is registered. There is no `risk` field anywhere in the approval code path (grep of `tools/approval.py`, `session_pending_controls.py`; NV for plugins). The `description` (e.g. "recursive delete") is the only human-readable risk label; the card must not promise a risk badge.
- SSE `approval.request` event (canonical): `{event, run_id, timestamp, execution_generation, command, description, timeout_s?, edit?, request_id, allow_session, allow_permanent, choices?}` per `session_api_turn.py:305-310` + `api_server._approval_request_event` (`api_server.py:89-102`). Because `_approval_request_event` re-derives `choices` from `allow_*`, ordering is `once, session, always, deny`; `smart_denied` is not forwarded in canonical mode (the reduced `choices` carry it). SSE shape was derived from source, **NV live** (no run was started).
- Use `request_id` (SSE) = `prompt_id` (pending_controls) and keep `execution_generation` from the event/GET: both are required in the answer.
- Redaction (V): `command` and `description` go through `_redact_approval_command` → `redact_approval_display(force=True)` (`gateway/run.py:564-574`, applied at `session_pending_controls.py:30-31` and `api_server.py:95-96`) — credential-shaped values are masked even if `security.redact_secrets` is off, and hidden characters are surfaced. The raw command still executes; the card sees only the redacted copy. For clarify, `question` and `choices` are redacted the same way (:46-47). The exact masking pattern list lives in `agent/redact.py` and was not audited. NV.

## Recommended sidecar flow

1. Startup: `GET /v1/capabilities`; log `features.run_unknown_resolution` (true ⇒ canonical) and `features.run_approval_response` / `approval_events` (`api_server.py:50`).
2. Observe `approval.request` on `GET /v1/runs/{id}/events` or poll `GET /v1/runs/{id}` (`status:"waiting_for_approval"`, `pending_controls[]` where `kind=="approval"`, plus top-level `execution_generation`).
3. Answer: `POST /v1/runs/{id}/approval` `{"request_id","execution_generation","choice"}`; choice ∈ prompt's `choices`.
4. Map errors: 400 `invalid_params` → client bug (fix, don't retry); 409 `stale_generation`/`approval_not_pending` → drop the card, refetch `GET /v1/runs/{id}`; 404 `run_not_found` → run gone; 503 → retry after 1 s; 200 `already_resolved` → success.
5. Make `always` require an explicit confirmation in the app (persistent, no API undo).

## Not verified / limits
- Live instance mode and capabilities (no API key available); an approval was never triggered, so real response bodies and the SSE shape come from reading source only.
- Restart behaviour for a specific run id (exact 404 vs 409) not exercised.
- Redaction pattern coverage; plugin-added approval fields.
