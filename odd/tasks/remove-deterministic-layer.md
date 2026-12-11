# Remove the deterministic routing layer — Triage always decides

Feature: delete the env-driven pre-classifier layer (master switch, per-source
selector, agent roster, task-tag filter) so the diagram is the literal path:
Gateway → Triage → full_agent / quick_reply / delegate_agent, always.

## Specs

- S1. User image, verbatim layout: "Gateway — cli · voice · web" →
  "Triage — classify · small model" → exits "full_agent" (to Working memory
  assembly), "quick_reply — small model only", "delegate_agent — worker
  subagent". Triage is the only decider between Gateway and execution.
- S2. "la capa determinista no tiene mucho sentido, ¿no?" +
  "estoy pensando en quitarla por completo" +
  "me refiero a la parte determinista" — the deterministic layer goes away
  completely: no `WAKU_GRAPH_WORKFLOWS`, no `WAKU_GRAPH_<SOURCE>` /
  `WAKU_GRAPH_CLI` selector, no `WAKU_AGENTS` roster gate, no `routesForTask`
  tag narrowing of the triage offer.
- S3. "Diseñar la retirada completa" (user choice) — Triage bound for every
  door (CLI, dashboard, gateways); offered routes = quick/full plus the
  runnable inventory (gather, brief, installed eligible plugins).
- S4. "¿qué consecuencias tendría?" (user) — every consequence below is
  inventoried before code changes; nothing breaks silently (unknown-selector
  → loop style fallthroughs die with the layer).

## Design

- One shared binder replaces the 5 duplicated roster blocks
  (nim/src/waku.nim:299-313, nim/src/dashboard.nim:3363-3373,3459-3472,
  3635-3649,4909-4922): build inventory entries, roster = runnable agents,
  bind `triageGraphTurn` with `liveDelegateFor`. Per-turn roster rebuild
  (live inventory) stays; binder exception → nil seam fail-open stays
  (nim/src/dashboard.nim:3378 today), consciously preserved.
- `Settings.graphWorkflows` and `Settings.agents` fields die
  (nim/src/config.nim:95-97,107,153-154,226,236); literal inits in
  nim/src/arena_live.nim:95,249,272,314,377,477 updated in the same slice.
- Roster semantics (nim/src/delegate.nim:48,57-102): `delegateWorkers`
  (@["gather","brief"]) folds into the inventory source so `brief` — worker
  but no inventory card, alive today only via the enabled half
  (nim/tests/test_slice_c_delegates.nim:89-99) — stays offered without
  enrollment. `inventoryEntries` builtin filter switches from the enabled
  list to `workflowNames()` (precedent nim/src/selfinventory.nim:85) so the
  `gather` row survives `@[]`. `pluginWorkerNames` first call widens from
  named-only to roster-wide (plugin subset registry is already the boundary
  since worker-live-tools).
- Triage offer (nim/src/triage.nim): delete `routesForTask` (:82-105), its
  call (:408-413) and `mcpTaskTagsFn` (:358-373) + its 4 callers. `offered`
  becomes `@["quick","full"] & agentRoutes` straight into prompt enum and
  graph build (domain==build invariant unchanged). `deriveTaskTags`
  (nim/src/mcp.nim:152-175) SURVIVES — it also drives the MCP tool filter
  (nim/src/app.nim:351).
- App seam untouched: `Waku.graphTurn` nil-default + respond fail-open
  (nim/src/app.nim:108,227,244,435-437) stays — worker apps never bind
  (recursion guard) and tests inject nil seams.
- Surface: `data/integrations.toml:64,108,153` entries die; `.env.example`
  regenerated via scripts/generate_env_example.py (generated block from
  integrations; hand-written `WAKU_GRAPH_WORKFLOWS=1` line ~280 removed by
  hand). JS: views.js graphModeField/toggle/captions + observe.js caption
  rewritten. Docs: docs/triage-agents.md rewritten to the always-triage
  world; roadmap/tour/loop-vs-graph/agent-graphs/plugin-workers/
  orchestrator-instances mentions fixed in the same pass (AGENTS rule 9).
- Frozen Python half untouched (waku/config.py:286 flag stays; parity eval
  evals/deterministic/test_graph_flag.py pins the Python oracle, not Nim).
  Open: evals/hosted_docker/test_image.py posts `graph_workflows` to the
  Nim settings API — dies or rewrites with the toggle (T4).

## Tasks

- T1 (S1,S3): Delete Settings fields; one shared always-triage binder;
  rewire the 5 bind sites (waku.nim buildCliApp/runChat, dashboard
  ensureWaku/liveChatStreamFn/gatewayAgents//triage slash); arena_live
  literals. Route: worker. Commit per slice on explicit request.
- T2 (S2,S3): Offer = runnable inventory — delegate.nim roster fold
  (delegateWorkers in, brief survives), inventoryEntries arg ->
  workflowNames(), triage.nim offered without routesForTask/mcpTaskTagsFn,
  statusPayload agentsEnabled -> runnable roster (panel + topology stub).
  Route: worker. Depends on T1 binder shape.
- T3 (S2): Surface sweep — integrations.toml entries, .env.example regen,
  views.js/observe.js, settingsInfo/applySettings graph toggle/documented
  env names, dashboard graphSection `enabled` always-true simplification.
  Route: worker.
- T4 (S1,S3): Tests — delete test_triage_filter routesForTask cases +
  test_gateway_graph_select whole file + test_agent_plumbing parse cases;
  rewrite roster/topology/env pins (test_dashboard, test_app, test_session,
  test_slice_c_delegates, test_delegate, test_integrations,
  test_integration_rows, test_supervisor_hookup, test_cli scrub list,
  test_workflows helper); hosted_docker graph_workflows post dies/rewrites;
  NEW pins: triage bound per door with no env set, offered includes brief
  without enrollment, classifier fail-open unchanged. Route: worker.
- T5 (S4): Docs pass + full checks: docs/triage-agents.md rewrite,
  roadmap/tour/loop-vs-graph/agent-graphs/plugin-workers-design/
  orchestrator-instances-design, examples/plugins/textops notes;
  `make nim-test` + relevant pytest deterministic green. Route: inline.

## Open decisions (user sign-off before T1)

- D1. Slash commands `/triage` and `/gather` (dashboard, explicit user
  intent, commands layer not env layer): proposal = stay untouched.
- D2. Forced whole-graph per-source modes (`WAKU_GRAPH_TELEGRAM=gather` or
  `plugin:<name>` for every message on a door) die with the selector:
  proposal = accepted sacrifice, implied by "the LLM always decides".
- D3. Plugins become offered when installed+eligible, no enrollment step
  (consent surface widens; subset registry + per-node caps remain the
  boundary): proposal = accepted, flagged.
- D4. No kill switch remains: proposal = accepted; the in-graph fail-open
  to full_agent is the safety net.

## Log

- L1. "ya he hecho yo el push. Ahora vamos a explorar otro tema peliagudo,
  el clasificador/decisor que decide por que camino coger"
- L2. "la capa determinista no tiene mucho sentido, ¿no?"
- L3. "estoy pensando en quitarla por completo" / "¿qué consecuencias
  tendría?"
- L4. "me refiero a la parte determinista"
- L5. User image (S1): Gateway cli·voice·web → Triage classify·small model
  → full_agent / quick_reply (small model only) / delegate_agent (worker
  subagent); retrieval gate diamond on the full path.
- L6. User choice: "Diseñar la retirada completa" (design full removal).
- L7. User approval: "esta perfecto" — D1-D4 accepted as proposed
  (slash commands stay, forced whole-graph modes die, plugins
  auto-offered when installed+eligible, no kill switch).
- Evidence (parent + explorers, 2026-12-11): classifier map (triagePrompt,
  brace-slice parse, fail-open full, lore lines, gate separate decider);
  usage greps (WAKU_GRAPH_* only in nim core + integrations.toml + JS/docs;
  zero setters in hosted/ or scripts/); removal inventory (5 binder sites,
  brief-survival hazard, deriveTaskTags must survive, hosted_docker pin).
- L8. Implemented T1-T5 (2026-12-11): deterministic layer deleted per the
  Design above (worker T1-T4; parent T5 stale-reference sweep in
  plugins.nim comment + 7 docs). Evidence: `nimble test` exit 0, 2404 OK
  (19 fewer than the 2423 baseline — deleted suites/pins); pytest
  test_integrations + test_graph_flag + test_rulebook 48 passed;
  demolition grep clean outside the frozen Python oracle. Committed
  at the user's request ('commitea') in d81e50a (code, tests, surface,
  e2e) and this docs commit; no push by the agent.
- L9. E2E pin added at user request ("tendríamos que montar un test de
  todo este proceso"): test_skillinstall suite "skill approve to
  triage pipeline" walks install -> approve -> binder roster ->
  triageGraphTurn (scripted classify -> plugin:skillsum) ->
  pluginRunHeadless over the real installed .so. RED first: roster was
  @["gather", "brief"] — the chart listed the fresh skill while
  pluginWorkerNames/findLoadedPlugin dropped it (hotRegisterSkillGraph
  is chart-only). Fix: skillGraphApprove now also calls
  loadApprovedSkillPlugin (loadPluginGraphs at install, real host
  table if built else warm-style throwaway, fail-open, by-path dedup
  keeps replaced semantics). GREEN: 8/8 in suite, full `nimble test`
  2405 OK in 3m34s.
