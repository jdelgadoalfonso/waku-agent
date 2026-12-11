# waterfall-chat-reverse

Feature: the reverse link — from a waterfall turn back to the chat
thread and card that produced it. Needs a session/thread identity in
the trace, which does not exist yet.

## Specs

- S1: "Commitea ahora y abre la vuelta"
- S2: "session_id en la traza (tracer→turn_start→buildTurn) más ruta del chat a un hilo/turno concreto. El bloque que dejamos aparcado por grande en la fase del enlace."

## Tasks

- T1 (S1+S2, explore): map session/thread identity per gateway door (dashboard dock threads, CLI, gateways), tracer threading seams, chat routing/thread-opening and card anchors. Commit: — (exploration; this document)
- T2 (S1+S2, worker): producer — thread session_id through tracer turn_start → groupTurns → buildTurn payload (additive, absent on old traces). Commit: b9f2cd4, 1f1604f
- T3 (S1+S2, worker): frontend — waterfall turn head links to the chat thread/turn; chat route opens the thread and scrolls the card once, embed-safe. Commit: 4846542

## Log

- L1: user chose "Commitear ahora y abre la vuelta" (2026-12-11) after worker-live-tools was committed (a46566d, 1cdb6c5, 29ac44a; committed-range assess medium/not-due; independent verification PASS pre-commit). No push.
- L2: open scope: session_id threading (tracer field set at turn start from the door's session identity), payload field, chat deep route. Semantics per door (dashboard thread ids vs CLI/gateway aliases) is the open design question T1 must answer with evidence.
- L3: exploration done: Tracer has no session field; only production caller app.respond passes nothing today, but w.session.sessionId is in scope there and is exactly what chat_log rows get tagged with (guaranteed join). Dashboard thread ids are stable per thread (s-YYYYMMDD-HHMMSS / dashboard-…), CLI is literal 'terminal', gateways alias sessionId=source — all same-home threads are dock-openable via openConversation (switch semantics: moves the dashboard agent's session; history mode is read-only). groupTurns copies only turn_id/ts/user_message from turn_start — session_id threads there + buildTurn additive null-if-empty. Stamp only turn_start (events are never read for turn fields). Chat has no #chat route and no per-card DOM id; main.js drops hash segments beyond sub, so a #chat/<session>/<turn_id> parser can live in main.js like obsHashTurn; syncChatLogs force-scrolls to bottom on repaint, so scroll must be once-after-load. Open product decision: switch vs history opening mode (asked 2026-12-11).
- L4: user decision (2026-12-11): reverse link opens the thread in SWITCH mode (openConversation semantics — the dashboard agent moves to that thread, like the Gateway inbox), not read-only history mode. T2 producer launched in background in parallel (the stamp is mode-independent).
- L6: T2+T3 done (workers, parent-reviewed): Tracer.turn gains defaulted sessionId param stamped only on turn_start when non-empty; groupTurns copies it, buildTurn emits string-or-null; obsTurnHead draws 'View in chat' → #chat/<session>/<turn_id> guarded (session+turn present, not embed); main.js parses segments itself, consumes once (opening+done guards keyed session+turn), awaits openConversation (SWITCH per L4) then scrolls the sanitized card anchor once after re-checking the hash; renderChatLog wraps completed cards in chat-turn-<sanitized> anchors. Independent verifier PASS V1-V7 (own runs: trace/observability/app suites, node --check, pytest 30 passed; caveat: first-run gate makes consume inert symmetrically, no re-switch possible). Final gate: full `make nim-test` exit 0, 2393 OK; binary rebuilt with the link. Declared residuals: unknown session opens an empty thread and moves the agent (switch semantics, no fabricated miss notice); #chat falls back to the overview view behind the dock; historical/meta-less rows open the thread with no anchor; a later genuine repaint returns to bottom-scroll. Pending: user's restart + visual pass, commit on explicit request (proposed: producer slice, frontend slice, docs slice).
- L7: committed at the user's request ('cuando termine el worker, commiteamos todo lo que tenemos pendiente') together with the content-block and visualization fixes in eight slices: b9f2cd4 (producer), 1f1604f (payload + waterfall), 4846542 (reverse frontend), 1e59152 (excerpts), c5e2a39 (judge), 19f7c9e (brief robustness), 913e2b3 (span colours), then this docs commit. Tree clean; no push.
- L5: T2 done (worker, parent-reviewed diff): Tracer.turn(t, userMessage, sessionId = "") stamps session_id on turn_start only when non-empty (old shape byte-identical otherwise, silent tracer unchanged, no tracer field — snapshot param); app.respond passes w.session.sessionId at the sole funnel call site; groupTurns copies session_id ("" when absent), buildTurn emits string-or-null after turn_id. RED→GREEN: test_trace/test_observability/test_app exit 0 incl. join pin (turn_start.session_id == chat_log.session_id rows). No existing pin adjusted.
