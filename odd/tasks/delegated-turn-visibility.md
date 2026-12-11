# delegated-turn-visibility

Feature: delegated turns stay visible after reload, in the historical
waterfall, and inside the worker. Three slices in logical order.

## Specs

- S1: "nos falta visibilidad en los turnos delegados, ¿qué opinas?"
- S2: "Vamos a seguir el orden lógico que propones"

## Tasks

- T1 (S1+S2, worker): persist graph node timings in turn meta (`node_end` capture in `app.respond`) and render them from `histItem` after reload, identical to the live nodes row. Commit: a86c90d
- T2 (S1+S2, parent/worker): historical waterfall shows the delegation — `stepRow` admits graph/node/delegation/worker/cost events, delegated cost enters the per-turn total, headline carries triage route → delegate agent. Commit: a1999a2
- T3 (S1+S2, worker): worker internals observable — workers emit bounded tool-step events (name/ms/status only, no args or output) that land in the trace stamped by agent and can be drawn per turn. Commit: e01cb28

## Log

- L1: "nos falta visibilidad en los turnos delegados, ¿qué opinas?" (user, 2026-12-11)
- L2: parent proposal, three layers in order: (1) persist node timings in meta so the card survives reload (data already exists live); (2) waterfall/history shows delegation + delegated cost in per-turn total (data already in trace); (3) worker internals — tool calls inside workers are not traced today (`delegateLoopResult` hardcodes `toolCalls:@[]`); needs producer changes plus redaction/noise decisions.
- L3: "Vamos a seguir el orden lógico que propones" (user, 2026-12-11) — slices run T1 → T2 → T3.
- L4: T1 done (worker, parent-reviewed diff): app capture persists meta.nodes [{node, ms, error}] in visit order; histItem folds to the nodesRow map (last visit wins, older meta → no chips). RED→GREEN: test_app delegated pin KeyError→exit 0, python pin 23 passed. Not yet committed (commits in this feature after T3, or per-slice on request).
- L5: T2 done (worker, parent-reviewed money block): stepRow admits node_end/delegation/worker_done/worker_error/delegation_error/agent-cost rows; delegated dollars enter the per-turn total exactly once (completion cost wins over cost events, mirroring doneAgents; superseded rows keep priced_usd with counted usd=0); storyOf gains 'triage <route>' / 'delegated to <agent>' parts + additive delegate_agent/triage_route payload fields. RED→GREEN: delegated waterfall suite 6/6, peragent 12/12, neighbours exit 0, python 25 passed. Residuals: a numeric receipt total still replaces the whole per-turn total (pre-existing precedence, unchanged); new spans have no .wf-* colour rule (style.css out of worker surfaces) and fall back to default fill.
- L6: T3 design (parent, from producer reads): the parent already re-emits every child line to the trace via delegateTracePairs, so no new plumbing is needed. Gather/plugin workers run engine graphs whose node_end events die in the worker entrypoint observer — forward them sanitized {node, ms, error} only. Brief runs a tool-less loop and emits no cost line (its spend is invisible today, '$0.000' in the user's screenshot): its headless state gains summed loop usage so runBriefWorker emits the same cost line shape as gather/plugin under the no-invented-charge rule; llm events are NOT forwarded anywhere (would double-count against cost lines). Tool events from worker loops forward sanitized {tool, duration_ms, ok} only — never args/output — pinned with a privacy assertion.
- L7: T3 done (worker, parent-reviewed waku.nim wiring + sanitizers): gather/plugin emit one sanitized node_end child line per engine step (live via entrypoint observers; plugin also on failure/empty-reply paths, bare PluginFailed unchanged); briefWorkerState sums loop usage into state.usage (only when a call reported it) so brief books its first cost line, and forwards sanitized tool events live. Honest gaps: gather/plugin tool_events have no live producer today (state→lines half implemented and pinned only); a brief loop that raises loses partial usage (single error line, as before). Final gate: full `make nim-test` exit 0, 2358 OK; binary rebuilt with T1–T3. Pending: user's restart + visual pass (reload persistence, waterfall delegation, brief cost no longer $0.000) and commit on explicit request (proposed per-slice: T1, T2, T3).
- L8: committed at the user's request after choosing this phase order, one slice per layer: a86c90d (T1 nodes in meta), a1999a2 (T2 waterfall delegation; 658 lines — one cohesive unit with its 248 test lines, splitting by file would separate tests from the behaviour they pin, so the overage is reported rather than contorted), e01cb28 (T3 worker internals; similar test-heavy overage). Tree clean; no push. Next phase opened by user choice: link the chat card to the historical waterfall turn.
