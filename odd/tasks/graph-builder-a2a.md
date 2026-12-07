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
- [ ] T6: A2A phase-2 loopback HTTP + `agent.json` + SSE — route: worker (later slice)

## Log

- L1: user: "commitealo como propuesta y empezamos con la implementación, ¿cuantó tiempo estimas de desarrollo para aterrizar esta propuesta?" -> proposal committed as 8987c92 on feat/graph-builder-a2a with docs index fix, rulebook 17/17.
- L2: T1 landed test-first (RED undeclared makeTaskLineV2, GREEN v2 round-trip + v1 compat + payload). Verified: test_delegation 9/9, test_delegate green, test_plugin_workers green, test_workflows green, rulebook 17/17. Risk: none (additive wire, old readers ignore new keys).
- L3: T2 landed via worker (mxdlfaur-6-i8ox). Verified inline: test_graph_builder 14/14, test_delegation 9/9, test_delegate green, test_plugin_workers green, test_workflows green, test_cli 38/38, rulebook 17/17. Assess: medium, writerSelfVerification (native untracked-declaration gap).
- L4: T3 landed via worker (mxdn5esb-7-kkp0). Verified inline: test_delegate 52/52, test_delegation 9/9, test_graph_builder 14/14, test_workflows green, rulebook 17/17. Parent builds v2 parcel with no_compile + read allowlist, gates done payload with fail-open. Risk: none (gate-only, no state.db writes here).
- L5: T4 landed via worker (mxdo8cru-8-i7qs). Verified inline: test_delegate 60/60, test_delegation 9/9, test_graph_builder 14/14, test_supervisor 8/8, test_workflows green, rulebook 17/17. Phase-1 A2A over stdio supervisor, no network. Risk: none (parent-side framing, same-binary contract byte-identical).
- L6: T5 sweep. Nim full loop 109/109 suites green; rulebook 17/17; Python deterministic 3357 passed, 62 skipped, 2 failed pre-existing dashboard header (memory.js postJSON sites + diagram.js timers, files untouched by this branch). Risk: none (verification only).
