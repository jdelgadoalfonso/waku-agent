# chat-waterfall-link

Feature: the chat turn card links to the same turn in the Observability
waterfall. Forward link only; the reverse (waterfall to chat thread)
needs a session id in the trace that does not exist yet.

## Specs

- S1: "Commitear y abrir fase waterfall enlazada"

## Tasks

- T1 (S1, worker): backend turn_id — initial meta literal in app.respond carries turn_id (survives receipt failure); donePayload gains a top-level turn_id for the live card. Commit: 1a3b1b3
- T2 (S1, worker): chat card link — histItem copies meta.turn_id (receipt fallback); chatTurnCard renders uiLink to #observability/turns/<turn_id> after the receipt block, guarded on turn_id present and not in embed. Commit: 861f4b3
- T3 (S1, worker): observability deep link — parse hash segment 3, stash the wanted id until data loads, open + scroll once to the turn, one-line notice when the turn is beyond the newest 50. Commit: 861f4b3

## Log

- L1: user chose "Commitear y abrir fase waterfall enlazada" (2026-12-11) after the delegated-visibility feature was committed (a86c90d, a1999a2, e01cb28, 6d625ca; assess medium/not-due).
- L2: exploration map (gentle-ai-explore): meta already carries turn_id via the receipt mutation (app.nim:554) except when buildReceipt throws; histItem does not copy it; donePayload has no top-level turn_id. Routing already tolerates #observability/turns/<id> (main.js parses two segments, third dropped; observe.js can read it). Turns payload is the newest 50 regardless of window (maxTurns). No DOM id on turn rows; obsJump/OBS.jumped is the scroll-once template. Reverse link needs session_id threaded into the tracer — deferred.
- L3: scope agreed by design above: forward link only (T1-T3); reverse link declared out of scope until a session id exists in trace events.
- L4: T1-T3 implemented (worker, parent-reviewed precedence/deep-link lifecycle): meta literal snapshots turn_id (survives receipt failure; receipt mutation unchanged), donePayload top-level turn_id (param > live tracer > receipt > ""), histItem copy with receipt fallback, single waterfallLink funnel after receiptBlock outside .tele and embed-guarded, observe.js segment-3 stash → open + scroll-once (wantDone) with beyond-50 notice. Independent verifier PASS V1-V5 (own runs: test_app/test_dashboard exit 0, node --check, pytest 29 passed). Final gate: full `make nim-test` exit 0, 2358 OK; binary rebuilt with the link. Declared residuals: live link absent only when buildReceipt itself raises (link appears on reopen from persisted meta); re-arriving with the same id after plain navigation does not re-jump (scroll-once by design). Pending: user's restart + visual pass, commit on explicit request.
- L5: committed at the user's phase transition: 1a3b1b3 (backend turn_id), 861f4b3 (chat link + deep link), then this docs commit. Tree clean; no push. Next phase opened by user choice: live tool producers in workers (gather/plugin tool events with a real producer, brief with a real tool registry) — exploration first, since brief-with-tools touches the single-writer/read-only worker boundary.
