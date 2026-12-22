# Architecture — the whiteboard, refreshed

The same system as the two whiteboard diagrams from the previous videos
(the generic Harness/Loop/Memory/LLM-Ops one and the Hermes-specific one),
now with a file path on every box.

## Which half ships, and which half is the answer key

Waku ships as one Nim binary, built from `nim/`. The boxes below name the files
in `waku/`, because the Python half is the answer key: every phase of the Nim
port was verified against what those files do, so a reader who wants the
authoritative behaviour reads them. `nim/src/` mirrors the same pillars —
`loop.nim`, `memory.nim`, `graph/engine.nim`, `dashboard/` (its facade
is `dashboard.nim`), `mcp.nim` and `integrations.nim` — and
[../nim/README.md](../nim/README.md) maps the rest.

**`waku/` is frozen.** No new capability and no new behaviour eval lands there,
and new work goes to `nim/`. It stays in the tree for three reasons. It is the
parity oracle. `evals/deterministic/` still runs and guards this repository.
And the Nim port reads its own manifest:
`nim/src/dashboard/static_embed.nim` embeds `data/static`, and
`nim/src/waku.nim` reads `../waku.nimble` (that is `nim/waku.nimble`). The provider and
connection registries both halves read live in `data/`. `hosted/` stays Python
and stays unchanged, with its own Elastic License 2.0.

```mermaid
flowchart TB
    subgraph GW["Gateway Interface — waku/gateway/"]
        CLI["cli.py (default)"]
        VOICE["voice.py (wake word)"]
        TG["telegram.py · discord.py · whatsapp.py (optional)"]
    end

    subgraph RUN["Ephemeral Agent Run — everything here is rebuilt per turn"]
        WM["Working Memory — runtime/session.py<br/>SOUL.md + memory context + chat history"]
        subgraph LOOP["The Loop — loop/agent.py"]
            LLM["LLM call<br/>(loop/models.py)"]
            TOOLS["Tools — tools/<br/>calendar · notes · messages · search · MCP · …"]
            LLM -->|tool calls| TOOLS -->|results| LLM
        end
        WM --> LLM
        GUARD["end-loop guardrails:<br/>no-tool-call exit · max iterations"]
    end

    GW --> WM
    LLM -->|reply| GW

    subgraph MEM["Memory — waku/memory/"]
        GATE{{"retrieval_gate.py<br/>'does this turn need memory?'"}}
        PROC["procedural/ — SKILL.md<br/>how to act"]
        SEM["semantic/ — facts (FTS5,<br/>or Supabase pgvector)"]
        EPI["episodic/ — dated events"]
        CONS{{"consolidation.py<br/>'only after N new chats'"}}
        DB[("state.db — one SQLite file")]
    end

    WM -.->|every turn| GATE
    GATE -->|only if needed| SEM & EPI
    PROC -->|on keyword match| WM
    GW -->|save messages| DB
    CONS -->|distill into facts| SEM
    CONS -->|one episode| EPI
    SEM & EPI --- DB

    subgraph OPS["LLM Ops — waku/ops/ + evals/"]
        TRACE["tracing.py — 1 trace/run<br/>JSONL always · OTel → Phoenix/Langfuse<br/>every model call · 1 receipt/turn"]
        DET["evals/deterministic — 0/1<br/>'did the right tool fire?'"]
        JUDGE["evals/judge — scored %<br/>'was the reply good?'"]
        RGATE{{"release_gate.py"}}
        TRACE --> DET & JUDGE --> RGATE -->|eval passed| SHIP["release: new prompt/<br/>model/config version"]
    end

    RUN -.->|every event| TRACE
```

## The short version

```mermaid
flowchart LR
  GW["Gateway<br/>cli · telegram · voice · dashboard"] --> WM["Working memory<br/>SOUL.md + memory + history"]
  WM --> LLM
  subgraph LOOP["The Loop — loop/agent.py"]
    LLM["LLM"] -->|tool call| TOOLS["Tools<br/>create_event · list_events<br/>search_web · save_note · …"]
    TOOLS -->|result| LLM
  end
  LLM -->|reply| REPLY["Reply"] --> GW
  GATE{{"Retrieval gate<br/>does this turn need memory?"}} -. only if needed .-> WM
  MEM[("Memory — state.db<br/>SQLite + FTS5<br/>semantic · episodic · procedural")] --> GATE
  REPLY -. save chat .-> MEM
  MEM -->|every N chats| CONS["Consolidate → facts"] --> MEM
  REPLY --> OPS["LLM Ops<br/>trace → eval → gate → release"]
  OPS -. improved prompt/config .-> WM
  WM -.- WATERMARK["waku-agent · Sean's AI Stories · @ShenSeanChen"]:::wm
  classDef wm fill:none,stroke:none,color:#9aa0aa,font-size:11px;
```

> _Architecture of **waku-agent** — built on the series
> ([@ShenSeanChen](https://github.com/ShenSeanChen)). Code is MIT; **this diagram is licensed CC BY-NC-SA 4.0** —
> reuse it with credit to the channel, not for commercial resale._

### Which memories earn a slot

Retrieval finds the top facts for a message and, by default, puts all of them
in the prompt; consolidation keeps every fact the summariser proposes. With
`WAKU_SLOT_GATE=jev` and a `TYPESAFE_API_KEY`, Jev decides both
(`waku/memory/slot_gate.py`, spec 005): one call scores every retrieved fact on
"how much does leaving this one out change the answer?" and keeps those at
0.5 or above, which scored 12 of 12 on `lab/jev-system-one`'s cases; and
each proposed fact is scored on whether a later answer would need it before
it is stored. Any failure keeps today's behaviour, so a slow judge never costs
a memory. The turn card says how many it kept.

### MEMORY.md vs state.db

Some assistants (e.g. Hermes) keep long-term memory as a single `MEMORY.md`
markdown file. Waku keeps the *queryable* source in `state.db` (the `facts` and
`episodes` tables, keyword-searchable via FTS5) **and** regenerates a readable
`~/.waku/MEMORY.md` mirror after every turn — so you get both: a real file you
can open, backed by a sturdy database. The dashboard's **Memory** tab is the
friendly view; the **Data** tab shows the raw `state.db` tables.

Each fact is also written to `~/.waku/memory/<id>.md`, one file per fact, in
the same pass. That is the layout of Claude Code's memory, which the Waku
Memory importer already uploads one memory per file. Episodes, `MEMORY.md` and
`state.db` are never written there (spec 003).

### Kept facts reach Waku Memory

When a `waku_memory` MCP server is connected, `app.py` gives consolidation a
`remember` callable, and consolidation sends every fact it keeps to Waku Memory
with `memory.remember` (kind `fact`, or `reference` for company research),
right after storing it locally (spec 006). Waku's MCP client names itself `waku-agent`, which Waku Memory labels
as Origin `waku`. The summariser also keeps research findings
(companies, products, markets, prices, launches) and flags a batch that is
company research. Facts from a flagged batch go to scope
`project:Company brain`; all other facts go to scope `global`. The
`consolidation` event lists the kept facts with their Waku Memory ids.

The `facts` table records each pending send with `synced = 0` and the scope.
A failed send is logged and never fails the turn, and the next consolidation
sends pending facts before new ones. Each kept fact in the event carries
`sent`: true when Waku Memory took it, false when it did not, and null without
Waku Memory. When `sent` is false, the chat's card reads "Kept on this agent
only" and says Waku Memory did not answer, and the receipt reads "2 kept, 2 on
this agent only", so neither claims a fact Waku Memory never stored. Rows from before spec 006 count as sent,
because the capture shim imports that backlog from `memory/<id>.md`. Hosted
containers consolidate every turn; laptops consolidate every 6 exchanges.
Without a connected server, nothing is sent.

### Research reports reach Waku Memory whole

The bundled `research-report` skill teaches the house language and the
waku-report v1 format (spec 007): one Markdown document whose first line is
`<!-- waku-report v1 -->`, with fixed sections and fenced JSON blocks
(`waku-metrics`, `waku-chart`, `waku-compare`, `waku-timeline`,
`waku-sources`) that waku.one renders. The format is frozen; a new component
is a new block name. When a turn's reply has that marker on a line of its
own, `waku/memory/reports.py` sends the report through the same `remember`
callable as one `semantic` memory, scope `project:Company brain` for company
or market research (one small-model question) and `global` otherwise. The
chat reply becomes the sentences before the marker plus "Report saved", the
turn emits a `report` event `{title, memory_id, scope, summary}` before
`done`, and the chat log keeps the short reply with the card in its meta.
The dashboard's chat draws that card (title, summary bullets, "Open report"
to `/memories/<id>` on www.waku.one, or on the waku.one site framing it), and
under it the facts a `consolidation` event says the turn kept (spec 008).
Without Waku Memory, or when the send fails, the reply keeps the whole
report and there is no event.

A turn saves at most one report. The model's own `memory_remember` tool
refuses a body holding the marker line, and if a report was saved by the
model anyway, `save` sends nothing more and the card points at that memory.
The skill says to name only the "treg cost" and never a total: the receipt
is the one place a turn's total is shown.

### Research reads the company brain first

A turn is research when the `research-report` skill matches its message:
research on companies, competitors or markets, or a request to save a brief,
summary or snapshot built from tool results ("save an audience brief to the
Company brain"). With
Waku Memory connected, `waku/memory/brain.py` runs `memory.search` twice before
the model's first call (spec 009): once for the subject (the message without
words like "research" and "the"), in every scope, and once for earlier
reports, kind `semantic`. The hits go into the system prompt under "What the
company brain already knows", each with its date and id, reports first, and
the skill says to start there, name the earlier report and its date, and
research only what is missing or older than 30 days. Each earlier report
found is read once with `memory.get` and goes into the prompt as its digest
(title, Summary, key numbers, at most 1,500 characters), and the loop cuts a
whole report the model fetched itself to its digest before each later call
(`reports.shrink_read`, passed to `run_loop` as `trim`). The same `trim`
step then cuts every other tool result longer than 4,000 characters that the
model has already read to its first 2,000 characters and a note
(`waku/loop/trim.py`); the newest results are always sent whole, and the trace
keeps every output whole. Each search is shown as
a `waku_memory_memory_search` tool call (waku.one reads its `entries` as
Used), the `done` payload and the turn's meta carry them as `used`, and the
dashboard's chat lists them under "Used from memory": a report as its title
and first Summary line, any other memory as its snippet without fenced code
or JSON (a search snippet of a report often starts inside its Sources
block). The searches are not
folded into the chat log. A failed search is logged and skipped; the turn
goes on without it.

Consolidation never keeps the assistant's own operating state: a treg balance,
credits, billing, a 402 or 429, a rate limit, a tool error or a token count
is stale within the hour and says nothing about the person (2026-10-05:
"User's treg balance is $0.759 USD" was kept). The summariser is told so,
and `consolidation.is_ops_state` drops whatever it proposes anyway.

A turn that answered from memory does not keep that memory again. The answer
repeats what it read, so the summariser proposes it as new facts (2026-10-05:
one recall turn sent five copies of a report's findings to Waku Memory).
`app.py` passes consolidation everything the turn read (what the retrieval
gate found, what research read first, and what the model's own Waku Memory
searches, gets and recalls returned), the summariser is shown it, and
`consolidation.restates` drops a proposed fact that has a number or a date
and whose every name, number and date is already in it. A new fact the person
adds ("Zep raised again in 2026") has something the memory does not, so it is
kept; a fact with no number is never dropped by this check.

A turn that saved a report consolidates with it (spec 009 B): the summariser
is told the findings are in the report, a fact whose subject the report names
is dropped, and at most two facts are kept, as the person's own (scope
`global`). A laptop batch that holds an earlier report turn reads that report's
title and summary from the chat log's meta.

Each tool card shows `cost_usd` and the provider when the result carries them
(treg's call, through the hosted relay too). `WAKU_UNAVAILABLE_TOOLS` names tools a deployment does
not offer, and the system prompt says not to call them; hosted containers set
it to treg's `balance` and `resources_list`, which the relay refuses.

### Capability requests: local drafts, duplicate checks and human publication

The always-registered `capability_request` tool drafts a missing capability as
one JSON document under `.waku/capability-requests/<request-id>.json` through
the atomic-write helper (`nim/src/capability_requests.nim`). The tool carries
the `capability` task tag; `draft` needs no credentials and sends nothing,
while `check` runs one read-only agent with a scoped registry that contains
only `github_read`, capped at eight reads and five `issue view` calls. Issue
search covers open and closed issues in the stored `target_repo`. A valid
verdict (`duplicate`, `related`, `new` or `unknown`) enters `checked` with its
candidates, content hash, timestamp and target; a failed read, malformed JSON
or an invalid verdict leaves the stored bytes unchanged. The dashboard's
`capability_check` action on `POST /api/session` runs the same check via
optional deps seams and publishes nothing. A fingerprint over the normalized
target repository, goal and missing capability makes an identical draft return
the stored artifact without rewriting it, while a revision by `request_id` is
allowed only in `draft` or `checked` and resets stored check and publication
evidence. The store can mark a `draft` or `checked` request rejected and keeps
the document. The bundled `capability-request` skill recognizes an explicit
feature request or a concrete goal blocked by an absent tool, and it keeps
transient failures, missing configuration and denied permissions out of
drafts.

The shared publisher (`publishCapabilityRequest` in
`nim/src/capability_requests.nim`) validates eligibility, applies a repository
override atomically before preview and confirmation, writes the issue body to
a private 0600 temp file, and calls `gh issue create` directly without a shell.
A `checked` request with `new` or `related` needs only confirmation; `duplicate`
needs `--allow-duplicate`; `draft` or `unknown` needs `--allow-unchecked`;
`rejected` and `publish_unknown` refuse. A successful run records the URL,
number, target, content hash, source and timestamp in `published`, and a later
attempt returns that URL without starting `gh`. A failed run, unparseable
success output or missing `gh` failure after start records `publish_unknown`
and never retries automatically; a reload-and-compare freshness guard refuses
to overwrite a request changed during the process call. `reconcile` searches
the stored target for the hidden request id and accepts exactly one matching
issue; `resolve` records a validated `https://github.com/<target>/issues/<n>`
URL or returns the request to `draft` with `--not-created`. The CLI
(`publish`, `reconcile`, `resolve`) shares this service; the `waku
capability-request publish` command previews the exact repository, title, body
and evidence, requires an interactive terminal, and never takes a bypass flag.
The local dashboard's Capability requests panel reads `capability_list` on the
existing `POST /api/session` dispatch and calls `capability_check`,
`capability_publish`, `capability_reconcile`, `capability_resolve` and
`capability_reject` through the same services. Publication opens a dialog
showing the target, exact title and issue body, duplicate evidence, the
contextual unchecked/duplicate overrides and a repository override; the
backend requires `confirm: true` and records source `dashboard`. The hosted
gateway's policy refuses `capability_publish`, `capability_reconcile` and
`capability_resolve` on `POST /api/session`, while `capability_list`,
`capability_check` and `capability_reject` remain local/read actions. No
publication action exists in the model registry.

### A skill can compile to a plugin

Skills are procedural memory: `matching_skills` copies a matched body into the
system prompt. The Nim half adds a second stage that the frozen Python half does
not have. `nim/src/graph/skillgraph.nim` validates a graph JSON in the plugin
schema, restricted to `llm` and `router` nodes; `skillgen.nim` writes one Nim
file from a fixed template; `skillcompile.nim` runs `nim c --app:lib` as a child
process with `PATH` and `HOME` only; `skillcache.nim` keys the `.so` by the
graph's canonical content under `<home>/skills-compiled/`; `skillinstall.nim`
publishes it into `<home>/plugins/<name>.so`; and the loop names the text
fallback when a step fails. The dashboard's `skill_graph_propose` and
`skill_graph_approve` actions on `POST /api/memory` are the only entry point:
the model drafts, a human submits, and the loop never compiles.
`Session.skillTurn` (filled by `wireMemory`) answers a matching turn from the
installed plugin in `runFullTurn`, after the system prompt is built, so a skill
with no plugin behaves as before and a compiled one skips the loop, its
streaming, the research reads and the MCP task filter.
[skill-compiler-design.md](skill-compiler-design.md) holds the schema rules, the
router contract and the known gaps.

### How a turn reaches a plugin

A user message meets a plugin through one of two doors. The gate offers routes; the loop answers through a matched skill.

```mermaid
flowchart LR
  U["User message - gateway"] --> G{{"Triage gate - offer from the inventory, narrowed by task tags"}}
  G -->|quick| Q["quick_reply"]
  G -->|full| F["full_agent - the loop"]
  G -->|plugin route| D["delegate_agent - same-binary worker"]
  F --> S{{"Matched skill plus installed plugin?"}}
  S -->|yes| H["headless plugin answer - no loop"]
  S -->|no| L["run_loop - skill text in prompt"]
  D -->|done or fail_open| R["Parent turn answers"]
  F --> R
  Q --> R
```

The gate builds its offer from the unified inventory (`nim/src/graph/inventory.nim`): built-in graphs, loaded plugin graphs and on-disk skills. It narrows that offer with the turn's task tags and fails open to the full offer when nothing matches, so filtering never leaves the orchestrator without options. Every offered agent route has a bound delegate built from the same list, so the model only picks a route something can receive.

The loop's own door needs no gate: when the turn's text matches a skill with an installed plugin, the skill answers headless inside the turn. A matched skill without a plugin runs as prompt text in the plain loop. A worker that fails answers `fail_open`, and the parent loop answers instead — one failure costs latency, never the turn.

### The turn receipt

Every reply in the chat ends with one line that says what the turn did and
cost (spec 011), for example `claude-sonnet-5 · 12.4k in / 1.9k out · $0.064
est | treg 2 · $0.030 | memory 4 used · 2 kept · report saved | $0.094`.
Clicking it opens a table of the same numbers, with each kept fact and the
report linked to its page on waku.one. `waku/ops/receipt.py` builds it once
from the turn's own events; the `done` payload carries it as `receipt`, the
chat log keeps it in `meta.receipt`, and the trace gets one `receipt` event.
It holds names, counts, dollars and ids, and never a tool's arguments or
output.

Every `tool` trace line (schema `v: 2`, spec 012) carries the turn's
`turn_id`, its `source` (`treg`, `waku_memory`, `local` or `mcp:<server>`),
its span kind (`tool`, `retrieval` or `memory_write`), `duration_ms`, `ok`
and on a failure `error`, `cost_usd`, `endpoint_id` and `provider` when the
result names them, the Waku Memory `query`, `results`, `memory_ids` and
`retrieval_trace_id`, and its `args` redacted and trimmed to 500 characters.
Every `llm` line carries `turn_id` and `cost_usd`. Where an OpenTelemetry
GenAI attribute exists, the OTel export uses it, mapped in one table
(`GENAI` in `waku/ops/observability.py`). The dashboard's Observability page
(`GET /api/observability`) reads these lines, and reads a line written
before spec 012 with the same functions, leaving empty what it cannot derive.
Each turn it returns carries `scores`: the five turn checks of
`waku/ops/turn_evals.py` (source `code`, value 1, 0 or null for n/a), run on
every read rather than stored, plus any `score` event written for the turn:
the AI judge's, written once when someone presses "Judge this turn" (spec
015, `docs/evals.md`). The judge's call carries an `X-Waku-Turn` id of its
own, so the metering proxy answers its exact charge.

Every turn has a `turn_id`, written on the trace's `turn_start` and
`turn_end`, on each `usage.jsonl` row and in the chat log's meta. Every model
call writes a `usage.jsonl` row and an `llm` event: the loop's with `kind`
`loop`, and the small-model calls around it with `gate`, `consolidation`,
`report`, `triage` or `quick` (`metered()` in `waku/ops/tracing.py`). When a
turn hits `max_iterations`, the loop makes one more call with tools off and
its `llm` event has `kind` `final` and `final_answer: true`; the waterfall's story line shows
it as "limit reached → final answer".

Model dollars are an estimate from `waku/ops/pricing.py`, marked "est". On
the hosted free tier, every model call carries `X-Waku-Turn`, and the
metering proxy answers `GET /v1/turns/<turn_id>/charges` with the exact
charge and the credits Waku Memory took (`hosted/README.md`); the receipt
shows those instead. A proxy that does not know the turn leaves the estimate.

## Which file is which

- `waku/gateway/` — how text gets in and out: `cli.py`, `voice.py` (wake word),
  `telegram.py`, `discord.py` and `whatsapp.py`, started by `runner.py` and
  `supervisor.py`. Gateways only move text.
- `waku/runtime/session.py` — working memory for one turn: SOUL.md, memory
  context and chat history.
- `waku/loop/agent.py` — the loop. `loop/models.py` — pluggable providers over
  two wire formats.
- `waku/graph/` — the engine, node factories and `workflows/` (triage): opt-in
  structure around the loop. The loop never changes, a graph node can be a loop
  turn, and every failure fails open to the plain loop.
- `waku/tools/` — what the agent can call: `calendar.py`, `google_calendar.py`,
  `gmail.py`, `apple.py`, `notes.py`, `messages.py`, `search.py`, `github.py`,
  `workspace.py`, `memory_admin.py`, the MCP client and `experimental.py`.
  `registry.py` decides which are registered. The per-turn filter decides which reach the model on a turn: `schemas_for()` sends only the tools whose tags match the turn, and a server without `tasks` in `mcp.json` reaches every turn.
- `waku/memory/` — semantic (FTS5), episodic and procedural (SKILL.md) memory,
  plus `retrieval_gate.py` (hero 1: does this turn need memory?) and
  `consolidation.py` (every N exchanges), `reports.py` (a research report
  goes to Waku Memory whole) and `brain.py` (a research turn reads Waku Memory
  first).
- `waku/ops/` — tracing (JSONL + OTel), the dashboard (localhost:7777),
  `release_gate.py`, and `compare_history.py` (the Compare arena's own JSONL
  scoreboard, never `state.db`).
- `data/static/` — the dashboard frontend, beside the provider registry. Read
  [context/design-system.md](context/design-system.md) before changing how
  anything looks.
- `evals/deterministic/` (0/1, pytest) and `evals/judge/` (DeepEval, scored).
  The two never mix. `evals/hosted_docker/` is a third tier for `hosted/`:
  0/1 and offline, but it needs a Docker daemon and its own CI job.
- `examples/` — teaching material, not product; one folder per topic.
- `nim/src/` — the port that ships, one file per box above: `loop.nim`,
  `memory.nim`, `graph/engine.nim`, `gateway.nim`, `mcp.nim`, `integrations.nim`,
  `dashboard/` (facade `dashboard.nim`; `dashboard/static_embed.nim`
  embeds `data/static` at compile time) and
  `waku.nim` (the CLI, reading its version from `../waku.nimble`, that is `nim/waku.nimble`). `waku/` is
  frozen at parity: it is the answer key, not a second place to add behaviour.
  [../nim/README.md](../nim/README.md) says what is ported and what is not.
- `~/.waku/` — runtime state: `state.db`, `calendar.ics`, `outbox/`, `traces/`.
  `WAKU_HOME` moves it; `make` sets it to the repo's own `.waku/`, which is
  gitignored. `waku/config.py` `resolve_home()` has the rules.
- `.env` — a model key is read from the environment, then the nearest `.env`
  from the working directory upward, then `<home>/.env`, the first one winning.
  A dashboard save writes to that nearest `.env` when one exists and to
  `<home>/.env` otherwise (`waku/config.py` `env_write_target()`).
  `waku/key_locations.py` reports those places to the setup page and to
  `waku connections`, as paths and yes or no, never a value.

## Design decisions worth stealing

- **The gate before retrieval** (not retrieval on every turn): a cheap-model judge
  answers "does this message need the user's memory?" — saves latency and, more
  importantly, keeps irrelevant memories from biasing answers.
- **Consolidation is batched** ("after N chats"), asynchronous to the reply path,
  and loss-safe: if the summarizer fails, the chat log stays unconsolidated.
- **Deterministic evals and judge evals never mix.** One is a unit test, the other
  is a scored opinion. The release gate requires 100% of the first and a threshold
  on the second.
- **Every layer has a boring default and a documented upgrade** — FTS5 → pgvector,
  mock calendar → Google Calendar, JSONL → Phoenix/Langfuse. The default is always
  zero-signup.
- **Graphs wrap the loop, never replace it.** When a turn needs shape (parallel
  steps, explicit routing), an opt-in graph workflow (`waku/graph/`) arranges nodes
  around the untouched loop — the `full_agent` node IS `run_loop`. Routers are plain
  code reading state a model wrote; every failure fails open to the plain loop; the
  dashboard renders the topology from the engine's own `describe()` so the picture
  can't drift. See `docs/agent-graphs-design.md`.

## What this deliberately is not

This tree, `waku/`, is not a framework, not multi-agent, and not production.
(Still not multi-agent even with graph workflows: a graph's `agent_node` is the
same loop invoked as one step — no peer-to-peer agent messaging, execution
follows the edges deterministically.) It's the readable blueprint — OpenClaw
and Hermes are the products; this is the afternoon read that explains them.
`hosted/` runs this same loop as a service instead; it is a deployment of
waku, not a second architecture (conventions.md §3). Spec 001 designed it and
it runs at agent.waku.one, one container per person. Each container reaches
that person's Waku Memory on its own: the gateway mints their Waku Memory key
at their first sign-in, and every start passes it in (spec 004). Every turn
then sends the facts it keeps to that Waku Memory (spec 006). Each can call
treg through the metering proxy, which holds the platform's treg token and
charges each call to the person's credits. A laptop reaches treg directly on
the person's own account, once `waku connect treg` has signed them in (spec
007). waku.one reads a person's chat history through the gateway's
`/v1/conversations` routes, which forward to the container's own
`/api/session`; the container keeps the one copy (spec 007). waku.one shows
the agent's own chat by framing `/embed/chat`, the dashboard's chat column
alone: `POST /v1/embed` gives it a one-time code, the code becomes an embed
session that reaches only the chat's routes, and only the origins in the
gateway's `WAKU_EMBED_ORIGINS` may frame the page (spec 008, and
`hosted/README.md`).
