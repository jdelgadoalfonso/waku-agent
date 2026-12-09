# Graph-builder via A2A (orchestrator-spawned clone)

Two-line header: the orchestrator spawns a clone of itself as graph-builder to author skill graphs over A2A. Single writer stays with the orchestrator, compilation stays human-gated.

## Specs

- S1: "el orquestador sea capaz de levantar otra instancia de si mismo pero que se encargue de hacer un grafo o skill (compilada a plugin de Nim o no)" — new `graph-builder` worker role on the same binary, explicit `targets` as spawn params, no inventory discovery in the child.
- S2: "ya sepa lo que tiene que hacer y que tenga todas las herramientas disponibles y memoria para hacerlo. Pero que no tenga que buscarlo el mismo" — parent-curated `context_curated` (mem_text + skill_md + cards) and read-only dry-run capability (validator + skillgen); no live `state.db` in the child.
- S3: "el state.db y trazas debe ser escrito por el orquestador" — child proposes `facts_to_keep`, `trace_events`, `tool_intents`; parent validates and writes; fail-open on any child failure.
- S4: "seguiria dejando en manos del humano que se compilara el plugin" — `no_compile:true` explicit; worker may validate and generate text only; `skillcompile`/`skillinstall` stay behind dashboard `skill_graph_approve` with a human.
- S5: "La comunicacion podria ser usando el protocolo A2A" — minimal A2A in two phases (1: same-binary stdio JSON-RPC with `message/send`, `tasks/get`, `tasks/cancel`; 2: loopback HTTP with `agent.json` + SSE); `v=2` parcel extends `v=1` wire without breaking old readers.
- S6: "Every behaviour change gets a deterministic eval" — new evals for `v=2` round-trip, validator fixtures, and fail-open paths; rulebook green; full `nimble test` green.

## Tasks

- [x] T1 (S5): `v=2` wire extension in `delegation.nim` plus readers — route: inline
- [x] T2 (S1,S2): `graph-builder` worker role with explicit targets + curated context, read-only — route: worker
- [x] T3 (S3,S4): parent write-back (facts/traces) and `no_compile` gate — route: worker
- [x] T4 (S5): A2A phase-1 stdio mapping (`message/send`, `tasks/get`, `tasks/cancel`) — route: worker
- [x] T5 (S6): deterministic evals + rulebook + full suite — route: inline
- [x] T6 (S5): A2A phase-2 loopback HTTP + `agent.json` + SSE + one-shot token, gated by `WAKU_A2A_HTTP` (off by default, fail-open to phase-1 stdio) — route: inline (two sequential slices: server, then parent transport)
- [ ] T7 (S2,S3,S4): harden the phase-1 advisories — parcel capabilities must equal the allowlist exactly, parcel `goal.slug` must equal the route slug, compile intent is refused recursively (payload top level plus inside `graph_json`), and a parcel-named model must match the reported `usage.model`/cost models — route: inline

## Log

- L1: user: "commitealo como propuesta y empezamos con la implementación, ¿cuantó tiempo estimas de desarrollo para aterrizar esta propuesta?" -> proposal committed as 8987c92 on feat/graph-builder-a2a with docs index fix, rulebook 17/17.
- L2: T1 landed test-first (RED undeclared makeTaskLineV2, GREEN v2 round-trip + v1 compat + payload). Verified: test_delegation 9/9, test_delegate green, test_plugin_workers green, test_workflows green, rulebook 17/17. Risk: none (additive wire, old readers ignore new keys).
- L3: T2 landed via worker (mxdlfaur-6-i8ox). Verified inline: test_graph_builder 14/14, test_delegation 9/9, test_delegate green, test_plugin_workers green, test_workflows green, test_cli 38/38, rulebook 17/17. Assess: medium, writerSelfVerification (native untracked-declaration gap).
- L4: T3 landed via worker (mxdn5esb-7-kkp0). Verified inline: test_delegate 52/52, test_delegation 9/9, test_graph_builder 14/14, test_workflows green, rulebook 17/17. Parent builds v2 parcel with no_compile + read allowlist, gates done payload with fail-open. Risk: none (gate-only, no state.db writes here).
- L5: T4 landed via worker (mxdo8cru-8-i7qs). Verified inline: test_delegate 60/60, test_delegation 9/9, test_graph_builder 14/14, test_supervisor 8/8, test_workflows green, rulebook 17/17. Phase-1 A2A over stdio supervisor, no network. Risk: none (parent-side framing, same-binary contract byte-identical).
- L6: T5 sweep. Nim full loop 109/109 suites green; rulebook 17/17; Python deterministic 3357 passed, 62 skipped, 2 failed pre-existing dashboard header (memory.js postJSON sites + diagram.js timers, files untouched by this branch). Risk: none (verification only).
- L7: T6 cut decided from the explorer map: the child binds 127.0.0.1 on an ephemeral port the parent reserved (`WAKU_A2A_PORT`), serves the graph-builder card at `/.well-known/agent.json` (public) and one JSON-RPC endpoint behind a one-shot bearer token minted per spawn (`WAKU_A2A_TOKEN`, constant-time compare, never logged). Phase-1 methods stay; phase 2 adds `message/stream` as SSE. The parent drives the turn (`message/stream` with the same `v=2` parcel as `params`) and reads frames back as child lines; no threads, one request per connection, `tasks/get` answers the last task and `tasks/cancel` keeps the phase-1 kill-path mapping. Bind failure in the child falls back to the stdio turn it already read. Gate off keeps today's path byte for byte.
- L8: T6 landed inline in two slices, committed as bd67bd2 (A2A server module + its pins), 79c4d30 (worker serves the loopback surface) and 1b6d5eb (supervisor transport + runner pins). Verified: test_a2a 13/13, test_supervisor 13/13 (8 old + 5 new), test_delegate 60/60, test_graph_builder 14/14, test_delegation 9/9, test_workflows 42/42, rulebook 17/17. The independent gentle-ai-verify sweep caught a missing strutils import in the moved runner tests; fixed and the suite re-ran green. Risk: item 3 (the supervisor spawn path is shared by every worker; the refactor preserves it and the suite pins it, and the whole A2A path is gated off by default). Push/PR remains the user's decision.
- L9: native review review-1bc2c7f1c77975c3 abandoned by user disposition after two reviewer provider timeouts (first muse-spark-1.3-contributor on the 4-lens group, then glyph-cluster:free on the reliability slot after the model change); authority reclaimed, no findings admitted.
- L10: T7 hardened inline and committed as T7 slice: parcel capabilities must equal the allowlist exactly, parcel goal.slug must match the route slug (parent gate plus worker refusal before any model call on both stdio and HTTP paths), compile intent refused recursively inside graph_json, parcel-named model pins usage.model and cost models. Verified: test_delegate 67/67 (7 new T7 pins), test_delegation green, test_graph_builder 14/14, test_a2a 13/13, test_supervisor 13/13, test_workflows 42/42, test_cli 38/38, rulebook 17/17. Risk: item 3 (gate-only hardening on the shared supervisor-adjacent delegate path; the whole A2A path stays gated off by default). Push/PR remains the user's decision.
