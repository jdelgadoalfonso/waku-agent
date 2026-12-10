# Graph-builder via A2A — system design

Status: IMPLEMENTED. Phase 1 (A2A over stdio) and phase 2 (loopback HTTP
surface behind `WAKU_A2A_HTTP`, `nim/src/a2a.nim`; optionally over an
AF_UNIX socket behind `WAKU_A2A_UNIX`) are in the tree; §6 keeps
the transport record.
Precedents: `agent-graphs-design.md`, `graph-plugins-design.md`,
`orchestrator-instances-design.md`, `skill-compiler-design.md`.
Scope: orchestrator spawns a clone of itself as `graph-builder` to author
skill graphs. Single writer rule holds: only the orchestrator writes
`state.db` and traces. Only a human compiles and installs `.so`.

## 1. What we are adding and why

Today the orchestrator delegates to one headless child over stdio with a
`v=1` task line (`trace_id, turn_id, task, context, budget`) and child
lines (`text|event|cost|done|error`). See `nim/src/delegation.nim`,
`nim/src/delegate.nim:115-139,200-236`, `nim/src/supervisor.nim:61-127`,
`nim/src/waku.nim:309-318,734-787`.

The child is capped by design: no `state.db`, no tools, no plugins, no
memory store, silent tracer, 30 s / 8 tool calls, 5000-char truncated
context (`nim/src/delegate.nim:21-29,90-96`). Only the parent writes
traces and DB (`docs/orchestrator-instances-design.md:29-30,43`). Remote
workers are explicit non-goal (`:16`).

Graphs and skills are authored only through the dashboard:
`skill_graph_propose` drafts and validates without compiling
(`nim/src/dashboard.nim:2038-2088`), `skill_graph_approve` re-validates,
checks `tasks == skillTasks(frontmatter)`, then compiles and installs
(`:2123-2185`). Pipeline: validator (`nim/src/graph/skillgraph.nim:317-397`),
generator (`nim/src/graph/skillgen.nim:42,178-179`), `nim c --app:lib`
with minimal env (`nim/src/graph/skillcompile.nim:106-158`), cache
(`nim/src/graph/skillcache.nim:220-246`), install to
`<home>/plugins/<name>.so` (`nim/src/graph/skillinstall.nim:159-231`).
Raw graph JSON only describes in the chart (`dashboard.nim:2093-2114`);
execution is `pluginRunHeadless` (`nim/src/worker_plugin.nim:99-159`).

A2A does not exist: no `agent.json`, no `tasks/send`, no `message/send`
in `nim/src`, `waku/`, `data/`, `docs/`. `AgentCard` today is a local
registry (`nim/src/graph/agents.nim:22-68`), not discovery. Reusable
pieces are MCP JSON-RPC and SSE (`nim/src/mcp.nim`, `nim/src/http.nim`,
`nim/src/dashboard.nim:1846-1848`).

Goal: let the orchestrator spawn a clone of itself in `graph-builder`
mode that already knows what to build, with curated memory and read-only
capability, without discovering anything itself, and return a validated
graph over A2A. Compilation stays human-gated.

## 2. Decisions

1. **No discovery in the child.** The parent passes explicit `targets`
   as spawn parameters. No `inventoryEntries`
   (`nim/src/graph/inventory.nim:58-99`) and no `agents.nim` lookup in
   the worker. The child never searches.
2. **Single writer.** The worker never opens `state.db`, never writes
   traces, never installs. It proposes `facts_to_keep`, `trace_events`,
   `tool_intents`; the parent validates and writes. Fail-open everywhere,
   same as today (`delegate.nim:202,228,236`).
3. **Human compiles.** `no_compile:true` is explicit in the parcel.
   The worker may run `validateSkillGraph` and `generateSkillNim` in
   dry-run only. `skillcompile` / `skillinstall` stay behind
   `skill_graph_approve` with a human.
4. **A2A minimal, two phases.** Phase 1: same-binary `startProcess`
   as today, speaking A2A JSON-RPC over stdio. No network, no auth.
   Phase 2: loopback HTTP with SSE, one-shot token per spawn, then mTLS
   if it ever leaves the machine. No peer-to-peer agent messaging;
   execution follows declared edges (`agent-graphs-design.md` rule).

## 3. Roles and naming

Canonical name: `graph-builder`. `grapher` is retired and must not be
used. CLI shape:

```
waku --role worker --agent graph-builder:<slug>
```

It extends the closed `delegateWorkers = gather, brief`
(`nim/src/delegate.nim:31`) with one new executable table entry and a
`--agent graph-builder:*` arm in `runWorkerCmd`
(`nim/src/waku.nim:727-799`). Card `kind: graph`, with `when_to_use`,
`cost`, `tasks` (`graph/agents.nim:22-68`).

## 4. Parcel contract (A2A payloads, `v=2`)

`v=1` stays readable. `v=2` extends `makeTaskLine` / `parseTaskLine`
and `makeChildLine` / `parseChildLine` (`delegation.nim:37-113`) with
new keys; old readers ignore them. A new deterministic eval pins the
extension.

### 4.1 Send: `message/send`

```json
{
  "v": 2,
  "trace_id": "...", "turn_id": "...",
  "agent": "graph-builder:<slug>",
  "goal": {
    "kind": "skill",
    "slug": "<slug>",
    "when_to_use": "one line",
    "tasks": ["tag1", "tag2"],
    "contract": "what the graph must return"
  },
  "targets": [{"name": "llm-summary", "kind": "llm"}],
  "context_curated": {
    "mem_text": "facts+episodes curated by parent",
    "skill_md": "reference SKILL.md text",
    "cards": [{"name": "...", "when_to_use": "...", "tasks": [...]}]
  },
  "capabilities": {"can_read": ["validator_dryrun", "skillgen_dryrun"], "can_write": []},
  "budget": {"timeout_ms": 30000, "max_tool_calls": 8, "model": "..."},
  "no_compile": true
}
```

Mapping: `goal` narrows today's free-form `task`
(`delegation.nim:12-14`, `delegate.nim:203`); `context_curated`
replaces the 5000-char truncation (`delegate.nim:90-96,212`) with a
parent-curated `mem_text` consumed as today
(`worker_plugin.nim:136`); `budget` extends
(`delegation.nim:39-41`, `delegate.nim:120-139`); `targets` replaces
inventory lookup; `no_compile` makes today's implicit split explicit
(propose validates in `dashboard.nim:2038`, approve compiles in `:2123`).

### 4.2 Return: artifact set in `done`

```json
{
  "v": 2, "type": "done",
  "trace_id": "...", "turn_id": "...",
  "agent": "graph-builder:<slug>", "pid": 123,
  "payload": {
    "reply": "short chat summary",
    "graph_json": {"name": "...", "abi": 1, "tasks": [...], "nodes": [...]},
    "validation_report": {"ok": true, "errors": []},
    "facts_to_keep": [{"subject": "...", "content": "..."}],
    "tool_intents": [],
    "trace_events": [],
    "usage": {"kind": "plugin", "model": "...", "in": 0, "out": 0},
    "logs": [{"level": "info", "message": "..."}]
  }
}
```

Mapping: `graph_json` must pass `skillgraph.nim:317-397` (object,
non-empty `name`, `abi=1`, optional non-empty `tasks`, unique nodes,
`kind in {llm,router}`, `needs subset {llm}`, non-empty `prompt`,
non-empty `routes {label,dst,when}`, unique labels, `dst` in nodes or
`END`, DAG reachable from first, data-flow `{{key}}` in `inKeys`
written before or in `message|mem_text`, answerability via terminal
`llm` or `outKey:"reply"`); today it travels as raw text in
`done.payload.reply` and `propose.graph` (`dashboard.nim:2076-2087`).
`validation_report` mirrors today's `{ok:false,error}` (`:2070-2074`).
`facts_to_keep` is new by design because workers never write runtime
(`waku.nim:309-318`). `trace_events` reuses child `event`/`cost` via
`delegateTracePairs` to `notify` (`delegate.nim:162-171`). `usage`
reuses `pluginRunHeadless.usage` (`worker_plugin.nim:155-157`).
`tool_intents` stays `[]`; skill graphs forbid `tool`/`fetch`
(`graph/plugins.nim:183-194`). `approve` still enforces
`tasks == skillTasks(frontmatter)` (`dashboard.nim:2162`).

Lifecycle: `submitted/working/completed/failed/canceled` with ids,
plus `tasks/get` and `tasks/cancel` wired to the existing supervisor
timeout/kill (`supervisor.nim:61-127`). Any timeout, non-zero exit,
invalid lines, foreign route, or empty reply fails open
(`delegate.nim:202,228,236`; `supervisor.nim:114-127`;
`triage.nim:295-299`).

## 5. `buildWorkerApp` delta (read-only)

Keep closed: no `state.db`, no live memory store, no write tools, no
plugin execution load, no `skillcompile` / `skillcache` /
`skillinstall`, no outbox. Open for reading only:

- `validateSkillGraph` and `buildManifestJson` / `generateSkillNim`
  in dry-run;
- the `goal` + `targets` + `context_curated` passed in the parcel;
- silent tracer and client as today.

No `loadPluginGraphs` execution path, no dotenv secret widening
(`skillcompile.nim:106-111` keeps `PATH`+`HOME` only).

## 6. A2A transport

Phase 1 (this proposal): `defaultWorkerRunner` keeps `startProcess`
of the same binary (`supervisor.nim:61-72`, `delegate.nim:115-118`)
with A2A JSON-RPC framing over stdio, reusing the `mcp.nim` seam
pattern and no new dependency. Methods: `message/send`,
`tasks/get`, `tasks/cancel`. Events stream as child lines; SSE comes
in phase 2.

Phase 2 (future): loopback HTTP server on an ephemeral port,
`/.well-known/agent.json` serving the `graph-builder` card, SSE
subscription reusing the dashboard/LLM SSE pattern
(`dashboard.nim:1846-1848`, `http.nim:153-155`). Auth: one-shot token
per spawn, then mTLS if it ever leaves loopback. Transport option: with
`WAKU_A2A_UNIX=1` the same HTTP/SSE surface runs over an AF_UNIX socket
in a per-spawn 0700 private dir (`$XDG_RUNTIME_DIR`, else TMPDIR)
instead of loopback TCP; the one-shot token still guards it, and
bind/connect failure falls back to the phase-1 stdio turn exactly like
TCP today. Dashboards and gateways reuse `reselectGraphTurn` and per-turn reassignment
(`dashboard.nim:2985-3036,3500-3511,4563-4578`).

## 7. Evals and docs

- New deterministic eval for `v=2` parcel round-trip and fail-open
  on unknown fields (extends `delegation.nim` parse tests, never
  greps source).
- New validator fixture: one good graph, one bad graph per rule in
  §4.2, asserting `validation_report` errors.
- Same PR fixes `docs/architecture.md` sentences this makes false
  (AGENTS.md hard rule 9) and records `graph-builder` in the worker
  list and dashboard agents panel.

## 8. Rollout

1. `v=2` wire + `graph-builder` worker returning uncompiled
   `graph_json` over stdio A2A, dashboard approve unchanged.
2. Loopback HTTP + `agent.json` + SSE.
3. Multi-target fan-out with structured merge in the parent
   blackboard. No peer-to-peer.

Out of scope: remote workers as default, auto-compile without a
human, peer-to-peer messaging, checkpoint/resume across processes.
