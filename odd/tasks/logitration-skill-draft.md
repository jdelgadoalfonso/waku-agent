# Logitration skill draft — skeleton, fact validator, rehearsal

Feature: apply the Logitration ideas verified 2026-12-12 (translator/validator
separation, who-provides derivation, bounded redraft, rehearsal-before-load)
to skill → graph generation and Nim code generation. Idea-only transfer:
no Logitration code, no dependency (upstream is BSL 1.1), no Prolog engine.

## Specs

S1: Deterministic skeleton first. `name`, `abi` and `tasks` are derived
from the SKILL.md frontmatter and injected into every draft — never asked
of, or trusted from, the model. A skill without `tasks:` drafts with no
tasks key; absent in both is equal, never an error.

S2: The skeleton is a runnable fallback graph: one `llm` node reading
`message`, writing `reply`, `needs ["llm"]`, prompt built from the skill
body plus the `{{message}}` placeholder, so a skill with no tasks and
prose steps still drafts a valid graph with zero model calls.

S3: Closed-vocab semantic validation with named reasons. The validator
refuses, with a reason naming the node and the offending fact: (a) a
graph where no llm node reads `message`; (b) an `outKey` that is neither
`reply` nor read by a later node; (c) a prompt placeholder not in the
node's `inKeys` (existing S9 rule, kept). `skillGraphProblems` returns
every applicable semantic reason, not only the first.

S4: Bounded redraft loop in propose. The draft model may refine the
skeleton, but its `name`/`abi`/`tasks` are overwritten from the
frontmatter before validation; validator reasons are fed back for at
most 2 further attempts; if the model text still does not validate (or
is empty/not JSON), propose returns the deterministic skeleton as the
draft instead of an error, so "no graph" cannot happen for a readable
skill. A missing/unreadable SKILL.md still errors before any model call.

S5: The compile cache key includes the generator template version.
`skillTemplateVersion` lives beside the template in `skillgen.nim` and
is folded into `skillCacheHash`, so a template change can never serve a
stale .so for the same manifest.

S6: Rehearsal before an approved skill counts as installed. After
install, the compiled plugin runs headless once on a fixed sample
message through `pluginRunHeadless`; an empty reply or a run error
refuses the approve (installed file removed, failure shape returned)
instead of leaving a skill that answers nothing. With no client
available to rehearse with, rehearsal is skipped (fail-open, logged),
never faked.

S8: Bounded loop instrumentation for later distillation. `turn_start`
records `skills: ["name@bodyhash"]` for the prompt-loaded skills
(top-2, same scorer as the prompt) — absent when none match or the
seam is unwired, so the old record shape is preserved. Each loop
`llm` span gains `prompt_hash`/`prompt_len` over the exact prompt
material sent, a 1000-rune bounded `reply_excerpt` when the iteration
produced text, and `tool_calls` names in order when it decided tool
calls. No prompt bodies are recorded; excerpts are text blocks only.

S9: Tool nodes in skill manifests, bounded by the existing worker
runtime boundary. Kind `tool` is admitted with `needs ["tool"]`, a
non-empty `outKey`, an `args` object whose string placeholders must
sit in `inKeys`, and a `tool` name from the read-only worker subset
catalog (`search_web`, `fetch_url`, `gmail_search`, `gmail_read` —
the exact set `buildWorkerTools` can bind, drift-pinned by test).
Any other tool name is refused with a named reason. The generated
Nim calls `h.toolCall` and writes the result to `outKey`; template
version bumps. Runtime enforcement stays where it already lives:
worker subset registry + per-node `allowed`, and the experimental
gate on the in-process `run_graph` path. Distillation translation
(consensus signature -> manifest) remains a later slice; this spec
is the capability it will emit into.

S10: Distillation translation (consensus -> manifest), bounded to what
T6 already proves. A consensus cluster (exact signature seen in >=2
successful attributed executions) translates step-by-step into a
manifest: llm steps become llm nodes reading `message` plus the
previous step's outKey (prompts supplied by the caller from SKILL.md
sections aligned by llm-step order, missing sections get a generic
continuation prompt); tool steps become tool nodes only when the tool
is in the S9 worker subset catalog, with args templated from the
consensus arg keys (intersection across the clustered executions,
key names only — never recorded values): every arg value is the
previous step's outKey placeholder, or `{{message}}` for a first-step
tool. OutKeys are `out<N>` per step, `reply` on the last node;
`name`/`tasks` are injected by the caller, never derived here.
Anything not emittable — a loop-only tool or a delegation step —
refuses the whole translation with every blocking step named
(never silently dropped). Exact signatures only: no subsequence
alignment, no router induction this slice. The emitted manifest
still has to pass the S3 validator, approve and rehearsal gates.

S11: Propose wiring. Before any model call, propose tries the
distilled path: harvest attributed successful executions from the
home traces (`cachedTraceEvents`), where attribution is the S8
stamp `slug@fnv1a64(body)` with the body-hash of the CURRENT
SKILL.md (stale-body executions never vote), cluster by consensus
(S10), and translate the best translatable cluster. Section
prompts come from splitting the current body on `## ` headings in
order. A distilled manifest that passes `skillGraphProblems`
after fact injection returns as the draft with
`draft_source: "distilled"` and zero model calls — including when
no draft backend is wired. No consensus, no translatable cluster,
or a distilled manifest the validator refuses falls through to
the existing flow unchanged (skeleton, bounded redraft, skeleton
fallback, honest backend errors). Approve is untouched: it still
compiles exactly the JSON the human submitted.

S12: Subsequence alignment fallback. When no exact-signature
cluster translates, propose may fall back to an aligned candidate:
a step sequence (by kind+name) that is a subsequence of at least
2 successful attributed executions of the skill, of length >= 2
(a bare all-llm candidate needs length >= 3: a two-llm chain is a
subsequence of nearly every execution and says nothing),
and not itself an exact execution signature. Candidates come from
pairwise LCS over the executions (bounded work: newest 48 per
skill), ranked by support descending, then length descending,
then tool-step count descending (the more specific observed
procedure wins ties over a bare llm chain), then signature
ascending — deterministic. Arg keys are the
intersection across supporting executions at greedy earliest
embeddings. Divergent steps outside the candidate are branch
behavior, not procedure: they are left for router induction
(S13, later), never silently claimed as covered. Exact clusters
keep precedence whenever one translates. Everything else (S10
translation rules, S11 fallthrough) is unchanged.

S13: Router induction over divergent branches, on explicit edges.
(a) Edge infrastructure: an llm/tool node may declare `next`
(successor node name or `END`); one edge model is shared by the
validator adjacency and `buildPluginGraph` — the pre-router chain
is sequential as today, a router edges to its route destinations,
and a node after the first router edges ONLY to its declared
`next` (`END`/absent = terminal; this is what lets a branch be
multi-step: today every post-router decl is jump-only, so a
routed branch silently stops after its first node). `next` on a
router, a non-string/empty `next`, or an unknown target is
refused with a named reason. Legacy manifests without `next`
keep today's behaviour exactly. (b) Induction: with >=2
translatable exact clusters for one skill (top 4 by vote),
distillation emits ONE manifest: the router first (`route`,
reads `message`, needs llm), then each branch's translated nodes
renamed `b<N>_`/`b<N>out<K>` (`reply` preserved) chained by
`next` and ending `END`. Route guards are induced tokens: a
`[a-z0-9]{3,}` word present in at least half of the branch's
execution messages and absent from every other selected
branch's messages (coverage desc, token asc) becomes
`{key: message, op: contains, value: token}`; a branch with no
discriminating token gets an unconditional route (the router's
LLM fallback decides). The induced manifest is served only when
`skillGraphProblems` is clean; otherwise distillation falls
through to the single-cluster flow. One translatable cluster
keeps the S10/S11 behaviour; aligned fallback unchanged.

S14: The propose result names its draft source in the status
message: `distilled` ("distilled from successful executions"),
`skeleton` ("deterministic skeleton"), or the model path when
`draft_source` is absent ("model draft"). The pending text drops
its model claim ("Drafting a graph…") since distillation asks no
model. Presentation only: same payload keys, same approve flow.

S15: Bounded reasoning budget for generated llm calls and the
graph draft (obs 850 implemented). Reasoning is no longer turned
fully off where the model must produce text: generated llm nodes
(total cap unchanged at 4096) and the skill-graph draft (total
unchanged at 8192) send `reasoning: {"max_tokens": 1024}` instead
of `"enabled": false`, so thinking is allowed but capped well
below the answer budget and cannot starve the reply to empty.
The router fallback choice (32 tokens, mechanical classification)
stays reasoning-off. Template version bumps (cache key folds it).
Per-model live measurement (empty-text rate, quality vs the
off baseline) remains a live follow-up on the user's models;
the deterministic pins cover the emitted requests.

S16: `self_inventory` joins the worker/skill subset (first read-only
loop-only tool admitted; `run_graph` stays excluded per L18, and
`list_events`/`engram_mem_search` remain loop-only this slice — each
needs its own seam decision: DbConn-free calendar access, MCP
connect-in-worker with allowlist and env hygiene). The compile-time
catalog (`skillToolNames`) and the `buildWorkerTools` registry grow
by exactly this name and the drift pin stays green; the generated
code path is unchanged (S9 `toolCall` seam). `Settings`, bundled
skill dirs and an MCP-presence signal are threaded through
`buildWorkerTools`/`pluginRunHeadless`/`pluginTaskRunner` and the
approve rehearsal, both paths calling the same binding function;
presence is derived parent-side only — a worker never connects to
an MCP server to learn it. Distillation signatures containing
`self_inventory` become translatable (the llm>tool>llm shape stage B
falsified); every other loop-only tool still refuses by name. The
registry pin that today lumps `self_inventory` with the
not-worker-safe list is updated to match. Template version bumps
if generated code changes; it does not if only binding changes.

S17: Constant-arg literalization in distillation (amends S10's
never-record-values rule, narrowly). Harvest captures, per tool
step, only closed-shape constant candidates: JSON strings of
length 1..32 over [A-Za-z0-9_.-], and number/bool scalars
(objects/arrays never). A key is emitted as a literal iff every
execution in the consensus carries the same key with the same
candidate value; otherwise it templates from the previous outKey
exactly as S10. Signatures still carry key names only, and
`inKeys` always declares the source key (post-V4). Literal
values appear verbatim in the draft JSON the human reviews
before approve; varying, long, spacey or nested values are
never literalized. This makes recorded constant args (the
stage-B `section="all"` shape) reproduce instead of templating
the previous llm's prose into an enum parameter.

S18: Unified per-turn decision seam (route + skill + retrieve).
One small-model call per wired turn, computed in `respond`
before the graph runs and shared by every consumer through a
per-turn cached decision (the seams today compute independently
3-4x per turn). Input: the user message, the triage route cards
(the `when_to_use` cards classify already injects), and every
distributable skill's name+description. Output JSON
`{route, skill, retrieve}`: route is one of the offered route
labels, skill is one skill name or null, retrieve is bool.
Resolution is per-field fail-open to today's behavior: an
invalid/missing route takes the current triage fallback, an
invalid skill name takes the deterministic token scorer
(top-2 semantics retained only on this fallback path), an
invalid retrieve takes today's gate call. When a field resolves
from the decision, its consumer makes NO llm call of its own:
the triage classify node reads the recorded route from state,
the retrieval gate is skipped or taken per `retrieve`, prompt
loading injects the chosen skill's body only (null => no skill
bodies, as a no-match today), `skillTurn` routes to the chosen
skill iff installed, and research detection reads the chosen
skill. The resolved decision `{route, skill, retrieve, source}`
is recorded on `turn_start` beside the existing stamps; stamps
keep today's `name@bodyhash` format (derived from the decision),
so distillation harvest is unchanged. Observability prefers
recorded stamps/decision over recomputing from `user_message`,
falling back to today's deterministic recompute for historic
turns. One metered `decision` ledger call, only when wired
with a small model; unwired agents stay byte-identical to
today. Pins are seam-level with scripted clients (valid,
no-JSON, per-field fallbacks, recorded shape, observability
preference); live selection quality is falsification-measured,
not pinned. A hosted classifier provider (e.g. Clef-2 via
Jev/SystemOne) may later sit behind this same seam; no such
dependency is added here — a 35B/BF16/CUDA/Python model cannot
embed in the local-first Nim binary.

S19: `engram_mem_search` joins the worker/skill subset (amends
S16's never-connects invariant narrowly; `run_graph` stays
excluded per L18, `list_events` stays loop-only). The tool is
not a Nim factory: it is the `mem_search` tool of the `engram`
MCP server, already connected parent-side in the loop registry
under the name `engram_mem_search` (its schema is the server's,
copied at connect time; no new schema is invented here).
Admission is by exact name only, in three parts. (1) Catalog:
`skillToolNames` grows by `engram_mem_search`, so skill
manifests and distillation signatures naming it validate and
translate exactly as `self_inventory` did in S16; the drift pin
compares the catalog against `buildWorkerTools` bound with a
connected search tool (this tool is conditional on a filtered
connection, unlike the unconditional subset entries). (2)
Registry: `buildWorkerTools` registers a supplied `mcpTools`
entry iff its name is exactly `engram_mem_search` — every other
MCP tool passed in (writes included) is refused by construction,
whatever any caller hands it; the tool rides the existing
`mcpTools` threading (headlessSkillRun, approve rehearsal,
pluginTaskRunner) unchanged, so in-process paths reuse the
loop's already-connected tool and spawn nothing. (3) Subprocess:
`runWorkerCmd` (plugin and brief roles) spawns exactly one
filtered connection at worker start via a new
`engramSearchTools` helper — only the stdio spec named `engram`
from `mcp.json` connects, only its `mem_search` tool survives —
with a scrubbed environment (PATH+HOME plus the spec's own
`env`, never the parent's full env; a pure helper pins the
scrub), replacing the explicit empty presence there and its
comment. Fail-open everywhere, as MCP already is: no spec, a
dead server or a failed call leaves the tool absent or answering
honest error text, never a fabricated result. Free-text `query`
args template from the previous outKey under S17 unchanged;
closed-shape constant queries literalize by the same rule.

S20: `list_events` joins the worker/skill subset via the ICS
seam (user chose ICS + Google merge, 2026-12-13; the
`db_connector` driver has no read-only URI open — spiked live:
`file:…?mode=ro` fails `unable to open database file`, its
`open` is plain sqlite3_open — so a genuine RO sqlite open is
not available to build on). The loop tool keeps its DbConn
source; the worker tool binds a home-based variant of the same
factory: local rows come from parsing `home/calendar.ics`
(SUMMARY/DTSTART/DTEND/DESCRIPTION-attendees, the file
`create_event` appends; no update/delete-event tools exist, so
the ICS is the complete local-created set), windowed, ordered
and limited exactly as `localEvents` frames them, formatted
byte-identically. The Google half is unchanged — same
token-file gate, fetch/clock seams, labelled sections and the
honest `Checked:` line — so loop and worker answers cannot
drift in framing. One shared tool factory takes the local
source as a closure (db in the loop registry, ICS in
`buildWorkerTools`); the registry door, catalog and
distillation admission follow the S16/S19 pattern, and the
worker holds no DbConn (single-writer rule intact). Fidelity
limits, stated: ICS carries no notes/ids (the loop output never
shows them either), and events enter the ICS only via
`create_event` — an event row written to SQLite by any other
path would be visible to the loop and invisible to the worker
until such a path exists. `buildWorkerTools` gains
`googleFetch`/`googleNow` seams (live defaults) threaded
through `pluginRunHeadless`/`pluginTaskRunner`/
`briefWorkerState` like the gmail pair; existing callers keep
working via defaults. `run_graph` stays excluded per L18.

S21: `github_read` joins the worker/skill subset, gated on
`settings.ghTool` exactly as the loop gates it (user:
"adelante" after the S20 close-out inventory). The tool is
the existing `makeGithubTool` factory — `gh` CLI allowlist
(issue/pr list/view/diff verbs only, numbers required where
the allowlist demands, `owner/name` repo validated, output
truncated), the same `GhRunner` seam and live adapter the
loop binds, and `settings.ghRepo` as the default repo.
Admission is conditional: `buildWorkerTools` registers it iff
the caller passes `ghEnabled` (the loaded `settings.ghTool`,
threaded through `pluginRunHeadless`/`pluginTaskRunner`, the
brief binding and the approve rehearsal — plus the
`headlessSkillRun` settings snapshot, which also starts
passing `settings.gmail`/`settings.ghTool` so the in-process
path binds the same subset the rehearsal and subprocess name,
closing the pre-S21 gmail asymmetry there). No credential is
threaded or read by waku code: `gh` keeps its own auth
(config under HOME, inherited by the subprocess as today).
Catalog and distillation admit the name by the shared check
when the gate is on; with the gate off the tool is absent and
a manifest naming it rehearses/fails honestly, exactly like
the gmail pair. `run_graph` stays excluded per L18.

S22: `gitlab_read` joins the worker/skill subset, gated
exactly as the loop gates it — `settings.gitlabTool` or a
present `settings.gitlabToken` (user: "vamos a por la
siguiente" after the S21 inventory; GitLab was next). The
tool is the existing `makeGitlabTool` factory bound from the
`settings` snapshot `buildWorkerTools` already receives
(url, token, default project — the subprocess loads its own
settings, the rehearsal and headless paths pass theirs, so
no new threading of the token itself is needed or done; the
token only ever lives in the worker process's own settings,
never serialized into a plugin). One new seam:
`gitlabGet` (live default) threaded like the gmail/gh
fetches, with a `DashboardDeps.gitlabGet` rehearsal seam
(nil resolves live). The factory's closed allowlist (mr/
issue list/view/diff, GET-only, project validated, output
capped) is the boundary; a flag-only registration with no
token answers the factory's honest not-connected sentence,
loop parity. Catalog and distillation admit the name by the
shared check; the drift pin binds the registry with a
gitlab-enabled settings snapshot. `run_graph` stays
excluded per L18.

S23: `browse_navigate` joins the worker/skill subset
GET-ONLY (user, 2026-12-13: "por ahora solo GET"). The loop
tool's surface is `{url, session_id?, method?, body?}` — no
form parsing exists; pure navigation is method absent/GET
with no body. The worker variant is the same factory with a
`getOnly` flag (loop default false, unchanged): schema and
description drop `method`/`body`, and the tool refuses
before any fetch when the method is not GET or a body is
present (defense-in-depth refusal also at the driver entry;
the live seam's silent POST->GET coercion is never relied
on, and 307/308 method preservation becomes unreachable).
The worker binds `liveBrowseFetch` by default — never
`adaptSearchFetch`, which would silently drop the DNS SSRF
check and the redirect walk; the driver's per-hop literal
SSRF guard runs on every hop either way. Gate: the settings
snapshot's `experimental` flag, loop parity (the fetch_url
unconditional-worker precedent does not carry over: this
tool drives a sessionful browser, fetch_url is one-shot).
Session persistence — RULED by the user 2026-12-13 on
return (ask_user_choice: "Persistir como el loop"): the
worker variant persists exactly like the loop (save + prune
`<home>/browse_sessions`), under the same accepted-exception
pattern as the gmail token refresh (L5), now named for
browse sessions too. The shipped S23 first cut had the
prudent ephemeral default (`persist=false`); the ruling
flips it (one flag at the tool call) with pins inverted to
assert persistence. The `persist` driver parameter remains
for direct callers/tests.
Catalog and distillation admit the name when gated on;
distilled `url` templates under S17 as always, a recorded
POST arg refuses honestly at runtime in the worker.
`run_graph` stays excluded per L18.

S7: Existing contracts hold: approve still compiles exactly the JSON
the human submitted (strict tasks equality stays as an assert,
order-insensitive set compare), propose still never compiles, and all
existing dashboard/skill suites keep their response shapes.

## Tasks

T1: S3 validator semantic rules + `skillGraphProblems` — `nim/src/graph/skillgraph.nim`, tests in `nim/tests/test_skillgraph.nim` (or the suite that owns validation pins) — route: worker — commit: 8131682
T2: S5 `skillTemplateVersion` folded into `skillCacheHash` — `nim/src/graph/skillgen.nim`, `nim/src/graph/skillcache.nim`, tests — route: worker (same unit as T1) — commit: 8131682
T3: S1/S2/S4 skeleton + inject + bounded redraft with skeleton fallback — `nim/src/dashboard.nim`, tests in `nim/tests/test_dashboard.nim` — route: parent inline — commit: ee19c0b
T4: S6 rehearsal at approve — `nim/src/dashboard.nim`, tests — route: parent inline — commit: 11f9389
T5: Full `make nim-test` + docs (`docs/status.md` skills line if it goes false) — route: parent — commit: 413c6e8 (docs)
T6: Distillation experiment — step signatures + consensus clustering core (`nim/src/graph/skilldistill.nim`, `nim/tests/test_skilldistill.nim`) and an offline report over `.waku/traces` — route: parent inline — commit: f4e6137
T7: S8 bounded instrumentation — skill attribution stamp (`trace.nim`, `session.nim`, `app.nim`, `memory_live.nim`) + per-iteration llm capture (`loop.nim`) + tests — route: parent inline — commit: d73fa21
T8: S9 tool kind in skill subset — validator catalog + args/outKey rules (`skillgraph.nim`), generator `genToolNode` + template version bump (`skillgen.nim`), rehearsal gmail threading (`dashboard.nim`), tests + drift pin — route: parent inline — commit: af3a82e
T9: S10 consensus->manifest translation — arg-key capture + intersection (`skilldistill.nim`), `consensusToManifest`, pins in `test_skilldistill.nim` (validates through `validateSkillGraph`) — route: parent inline — commit: fc0a149
T10: S11 propose wiring — trace harvest + body-section prompts (`skilldistill.nim`), `skillBodyOf`/`fnv1a64Hex` exported from `memory_live.nim`, distilled-first branch in `skillGraphPropose` (`dashboard.nim`), pins in `test_skilldistill.nim` + `test_dashboard.nim` — route: parent inline — commit: 06f1248
T11: S12 subsequence alignment — pairwise-LCS candidates + support ranking + aligned fallback in `distilledManifestFor` (`skilldistill.nim`), pins in `test_skilldistill.nim` — route: parent inline — commit: 22f8686
T12: S13a `next` edge infrastructure — `SkillNode.next` + adjacency/parse refusals (`skillgraph.nim`), manifest emission (`skillgen.nim`), decl parse + `buildPluginGraph` edges (`plugins.nim`), pins in `test_skillgraph.nim`/`test_skillgen.nim`/`test_plugin_graphs.nim` — route: parent inline — commit: 2580927
T15: S15 bounded reasoning budget — `skillgen.nim` template (llm nodes, version bump), `arena_live.nim` draft request, pins in `test_skillgen.nim`/`test_arena_live.nim`/`test_skillcache.nim` — route: parent inline — commit: 5b6dabe
T14: S14 draft-source label — status message in `proposeSkillGraph` (`data/static/js/memory.js`), pin in `test_dashboard.nim` — route: parent inline — commit: 6a0b81b
T13: S13b router induction — `ExecutionRecord.message` + harvest capture, token guards + `routerManifestFor` + precedence in `distilledManifestFor` (`skilldistill.nim`), pins in `test_skilldistill.nim` + `test_dashboard.nim` — route: parent inline — commit: 3628797
T16: S16 `self_inventory` into worker/skill subset — catalog (`skillgraph.nim`), registry + threading (`workertools.nim`, `waku.nim`, `worker_plugin.nim`), rehearsal threading (`dashboard.nim`), pins in `test_skillgraph.nim`/`test_registry.nim`/`test_skilldistill.nim`/`test_skillgen.nim` — route: worker — commit: 6be51db
T17: S17 constant-arg literalization — capture + intersection + emission in `skilldistill.nim`, pins in `test_skilldistill.nim` (recorded shape literalizes, varying/long/spacey template, scalar literal, signature unchanged) — route: worker — commit: 4e1a88e
T18a: S18 decision core — prompt/parse/per-field fallback, per-turn cache, recorded decision+stamps in `respond`/`memory_live`/`session` seams, scripted-client pins — route: worker — commit: 45f0c09
T18b: S18 consumption — triage classify node + retrieval gate consume the cached decision (no own llm calls when present), observability prefers recorded stamps, pins — route: worker — commit: 45f0c09
T19: S18 decision prompt/cap iteration — standalone decision prompt (own JSON schema, shared routeLegendFor), reasoning off, cap 1200 (`decisionMaxTokens`) in `memory_live.nim`/`triage.nim`, pins in `test_memory_live.nim` — route: parent inline — commit: 3596c4a
T20: S19 `engram_mem_search` into worker/skill subset — scrubbed filtered spawn (`mcp.nim`, `registry.nim` `engramSearchTools`), name-allowlist registration (`workertools.nim`), catalog (`skillgraph.nim`), subprocess threading (`waku.nim` plugin+brief), pins in `test_mcp.nim`/`test_registry.nim`/`test_skillgraph.nim`/`test_skilldistill.nim` (+ execution pin where the fake-registry pattern fits) — route: parent inline — commit: 8ca80ac
T21: S20 `list_events` into worker/skill subset via ICS — shared factory + ICS local source (`calendar.nim`), registry/catalog (`workertools.nim`, `skillgraph.nim`), seam threading (`worker_plugin.nim`, `waku.nim` brief), pins in `test_calendar.nim`/`test_registry.nim`/`test_skillgraph.nim`/`test_skilldistill.nim` + boundary-pin updates (refusal examples move to `run_graph`) — route: parent inline — commit: 56e8c12
T22: S21 `github_read` into worker/skill subset — gate+runner threading (`workertools.nim`, `worker_plugin.nim`, `waku.nim` brief/subprocess, `dashboard.nim` rehearsal + `DashboardDeps.ghRun` seam, `memory_live.nim` headless snapshot), catalog (`skillgraph.nim`), pins in `test_registry.nim`/`test_skillgraph.nim`/`test_skilldistill.nim`/`test_dashboard.nim` — route: parent inline — commit: 6d9aada
T23: S22 `gitlab_read` into worker/skill subset — settings-gate registration + `gitlabGet` seam (`workertools.nim`, `worker_plugin.nim`, `waku.nim` brief, `dashboard.nim` rehearsal seam), catalog (`skillgraph.nim`), pins in `test_registry.nim`/`test_skillgraph.nim`/`test_skilldistill.nim`/`test_dashboard.nim` — route: parent inline — commit: 060e502
T24: S23 `browse_navigate` GET-only into worker/skill subset — `getOnly` factory flag + refusals + no-persist driver flag (`search.nim`), registry/catalog (`workertools.nim`, `skillgraph.nim`), seam threading (`worker_plugin.nim`, `waku.nim` brief, `dashboard.nim` rehearsal seam), pins in `test_browse_session.nim`/`test_registry.nim`/`test_skillgraph.nim`/`test_skilldistill.nim`/`test_dashboard.nim` (+ pins beside loop POST pins, loop behavior unchanged) — route: parent inline — commit: d82680f

## Log

L1: User verbatim 2026-12-12: "ok, crea una rama específica para probar todo esto e implementa las mejoras que hemos aprendido de logitration en nuestro sistema" — branch `feat/logitration-skill-draft` off main at 8eeab47.
L2: Scope from the problem-by-problem mapping (Engram obs 849 rev. 6): strong fits A2/A3/A4/A8/B3/B6, partial A1/B4/B10 via skeleton + deterministic-first routing. Explicitly out: Prolog engine, Logitration code/deps, fork/JS/hyphen/path fixes (already landed), bounded reasoning budget (obs 850, separate experiment).
L3: T1+T2 worker slice committed 8131682 (semantic rules last + raise-first so existing error strings are unchanged; `skillTemplateVersion=1` in cache hash, golden `A61042460D75F987`; parent fixed `test_skillgen` fixtures outside the worker surface). T3 committed ee19c0b (skeleton/injection/redraft; propose error pins for empty/refused/not-JSON intentionally became skeleton-fallback pins). T4 committed 11f9389 (rehearsal at approve; nil client = logged skip). Docs: `docs/skill-compiler-design.md` propose/approve paragraphs rewritten to the new contract in the T5 docs slice.
L4: Direction change (user): formal-logic corroboration dropped; learning from successful loop executions chosen. T6 experiment (f4e6137): offline consensus over real traces found `self-knowledge` fragments with consensus (`llm` x2 tool-free; `run_graph`/`self_inventory` tool signatures x4/x2/x2 tool-blocked), `weekly-brief` long procedures singletons under exact signatures, and step-free turns signing empty (now refused by the harvest filter). No loop instrumentation yet: attribution stamping and per-iteration capture are the next build decision, gated on whether tool steps ever enter the manifest kinds.
L5: User: "si, vamos a implementar la instrumentación acotada primero" — T7 implements S8 only (stamps + bounded capture). Tool-kinds decision remains open and separate; capture records tool_call names and existing tool events already carry args/output, so no new value-level recording is added here.
L6: T7 committed d73fa21. Suites green: test_trace, test_loop (capture pins: fingerprint/excerpt/tool_calls, 1000-rune bound, hash determinism), test_memory_live (stamp pin), test_session, test_dashboard, test_app. Live effect: from the next dashboard start on this branch, turn_start carries `skills` stamps on wired turns and loop llm spans carry the bounded capture fields; distillation can now attribute executions without read-side keyword recomputation.
L7: User: "ahora tenemos que acometer el gap de la parte de herramientas" — T8 implements S9 capability only (validator + generator + rehearsal threading). No new tool policy is invented: the catalog is the existing worker-live-tools subset boundary (T3, user decision Log L5 in plugins.nim); `self_inventory`/`run_graph`/engram/calendar tools stay loop-only and distillation must keep refusing signatures that contain them.
L8: T8 committed af3a82e. Runtime boundary already existed (worker-live-tools T3: subset registry + per-node allowed + run_graph experimental gate), so S9 only widens the skill subset: catalog `search_web`/`fetch_url`/`gmail_search`/`gmail_read` drift-pinned against `buildWorkerTools`; kind/need correspondence (llm↔tool cross-declarations refused, keeping the old "rejects needs tool" pin meaningful); tool args placeholders/dataflow and reply answerability via any node; template v2 (golden `A61043460D75FB3A`); rehearsal threads box `settings.gmail`. Suites green: skillgraph 64, skillgen (tool execution with fake registry), skillcache, skillcompile, skillinstall, dashboard (incl. tool-rehearsal refusal pin). Distillation translation (consensus -> tool-node manifest) and loop-only tools (`self_inventory`, `run_graph`, engram, calendar) remain open.
L9: User: "ok, vamos a meter este slice" — the distillation->manifest slice as scoped in the preceding proposal: exact-consensus clusters only, llm + worker-subset tool emission, named refusal for everything else, no subsequence alignment or router induction.
L10: T9 committed fc0a149 (S10). `StepDesc.argKeys` captures sorted tool arg KEY names (values never read; signature unchanged), `consensusClusters` intersects them per step position, and `consensusToManifest(cluster, tasks, prompts)` emits llm nodes (message + prev outKey, caller section prompts by llm-step order, generic continuation prompt when a section is missing) and subset tool nodes (args templated to prev outKey, `{{message}}` when first), outKeys `out<N>`/`reply`; loop-only tools and delegations refuse with every step named. 9 new pins in test_skilldistill (emitted manifests pass `validateSkillGraph`; refusal naming; intersection; no recorded values anywhere). Neighbor suites green (skillgraph/skillgen/skillcache/skillcompile/skillinstall); full `make nim-test` EXIT=0, 2459 OK / 0 FAILED. RDD workspace assess: medium/under_budget, reviewDue=false, writer self-verification stands. Core only — no dashboard wiring yet: a caller still has to harvest attributed executions and supply section prompts (propose integration is a later slice).
L11: User: "vamos con el cableado en propose" — T10 wires the S10 translation into skillGraphPropose as a distilled-first draft source (S11), falling through to the existing skeleton/redraft flow whenever distillation does not produce a valid manifest.
L12: T10 committed 06f1248 (S11). `distilledManifestFor` harvests raw trace events by S8 stamp against the CURRENT body hash (`skillBodyOf`/`fnv1a64Hex` now exported from memory_live; `scoredSkills` uses `skillBodyOf` verbatim), tries consensus clusters in vote order, and propose serves the first validator-clean translation as `draft_source: "distilled"` before the backend check — zero model calls, backend-less OK; stale-body, unattributed, unclosed/empty-reply and failed-tool executions never vote, and no valid distilled manifest falls through unchanged. 14 new pins (9 harvest/sections in test_skilldistill, 5 propose in test_dashboard). Neighbor suites green (140 OK); full `make nim-test` EXIT=0, 2473 OK / 0 FAILED (worker-run verification). RDD workspace assess: medium/under_budget, reviewDue=false. Frontend does not read `draft_source` yet (no JS change needed); a distilled-source label in the UI remains a possible follow-up. Live falsification on the user's dashboard still pending.
L13: User: "dale" — in reply to the proposal to implement subsequence alignment next (weekly-brief-style long executions share no exact signature), leaving router induction for later. Scoped as S12/T11: exact clusters keep precedence; aligned candidates are the fallback.
L14: T11 committed 22f8686 (S12). `alignedClusters` builds pairwise-LCS candidates (kind+name keys, deterministic backtrack), keeps those supported by >=2 executions (newest 48 per skill), ranks support > length > tool-step count > signature, intersects arg keys at greedy earliest embeddings, and `distilledManifestFor` tries them only after every exact cluster fails to translate. Design fix during RED: a bare `llm>llm` candidate (support 5 in the rescue fixture) outranked the real procedure on support alone, so all-llm candidates now require length >= 3. 5 new pins in test_skilldistill (ranking, fallback, exact precedence, loop-only-exact rescue, refusal). Neighbor suites green (140 OK, worker-run); full `make nim-test` EXIT=0, 2478 OK / 0 FAILED (worker-run). RDD workspace assess: medium/under_budget, reviewDue=false. Remaining from the distillation outline: router induction over divergent branches; live falsification on the user's dashboard still pending.
L15: User: "vamos con la inducción del router" — the last deferred distillation item. Engine exploration found post-router decls are jump-only today (every existing router fixture uses single-node branches), so induction lands on explicit `next` edges (S13a/T12) shared by validator and engine, then token-guard induction (S13b/T13).
L16: T12 committed 2580927 (S13a). One shared edge model now lives in `skillgraph.buildAdjacency` and `plugins.buildPluginGraph`: sequential chain before the first router, routes from a router, explicit `next` only after it (`END`/absent terminal). `SkillNode.next`/`PluginNodeDecl.next` parse with named refusals (router-next, non-string/empty, unknown target); `buildManifestJson` carries `next` into generated describes. Legacy manifests without `next` unchanged. Pins: 5 validator pins (multi-step branches validate, three refusals, branch-isolation dataflow) + 1 compiled-plugin engine pin (guarded branch runs its full 2-step chain, other branch never executes, 2 llm calls). Suites green: skillgraph/skillgen/plugin_graphs/skillinstall.
L17: T13 committed 3628797 (S13b). `ExecutionRecord.message` captured at harvest; `routerManifestFor` induces over the top-4 translatable exact clusters: route router first, branches renamed `b<N>_`/`b<N>out<K>` chained by `next` to `END`, guards induced as discriminating tokens (in >=half the branch's messages, absent from other selected branches; coverage desc, token asc; none -> unconditional route). `distilledManifestFor` serves the induced manifest only when `skillGraphProblems` is clean, else falls through to the single-cluster flow; one translatable cluster keeps S10/S11 behaviour. 6 pins in test_skilldistill + 1 dashboard pin (propose serves the router, zero model calls). Neighbor suites green (167 OK, worker-run); full `make nim-test` EXIT=0, 2491 OK / 0 FAILED (worker-run). RDD workspace assess: medium/under_budget, reviewDue=false. The distillation outline from L4/L5 is now fully built (attribution, harvest, consensus, alignment, translation, wiring, router induction); live falsification on the user's dashboard still pending.
L18: User: "de las decisiones opcionales aparcadas diría que las que tienen sentido son todas excepto la de run_graph, para acotar recursividades y llamar a otro waku desde un waku hijo, al menos por ahora" — ruling recorded; asked for priority, user selected the UI draft_source label first (S14/T14). run_graph stays out of any worker/skill subset.
L19: T14 committed 6a0b81b (S14). `proposeSkillGraph` composes the status message from `r.draft_source` (distilled/skeleton/model draft) and the pending text is now "Drafting a graph…" (distillation asks no model). Pin in test_dashboard reads memory.js (RED observed, then GREEN; `node --check` clean; test_dashboard EXIT=0). RDD workspace assess: medium/under_budget, reviewDue=false. No rebuild needed to see it from a checkout (staticDir serves disk); a bare binary embeds at build time. Remaining welcomed parked items, in no committed order: read-only loop-only tools into the worker subset (run_graph excluded by L18 ruling), bounded reasoning budget (obs 850). Live falsification still pending.
L20: User selected the bounded reasoning budget from the parked items (ask_user_choice, after the L18 ruling that all parked items make sense except run_graph). Scoped as S15/T15: bounded `reasoning.max_tokens` on generation calls, router classification stays off, per-model live measurement deferred to the user's dashboard.
L21: T15 committed 5b6dabe (S15). Generated llm nodes and the graph draft now send `reasoning: {"max_tokens": 1024}` (totals unchanged: 4096 nodes, 8192 draft) instead of `enabled: false`; skillTemplateVersion 3 with refreshed skillcache golden `A61044460D75FCED`; router fallback choice stays reasoning-off (32-token classification). Pins: 2 new in test_skillgen (bounded llm calls; exactly one enabled:false left, the router), draft pin updated in test_arena_live, headless pin updated in test_skillinstall (caught by delegated verification, fixed parent-side, re-verified). Neighbor suites green and full `make nim-test` EXIT=0, 2494 OK / 0 FAILED (worker-run). RDD workspace assess: medium/under_budget, reviewDue=false. Remaining welcomed parked item: read-only loop-only tools into the worker subset (run_graph excluded per L18). Live falsification still pending — now also the place to measure the reasoning bound per model (empty-text rate and answer quality vs the off baseline).
L22: Live falsification stage A (2026-12-13, user in the dashboard on the rebuilt binary 5b6dabe+ad36b70, tree clean): `hello` shared only 1 token with the greeter description (below the >=2 scorer threshold, no skill loaded, no stamp); `good morning` stamped `greeter@A063452826AE1C93`. The first propose correctly fell through to a model draft (one stamped vote, no consensus) and that draft was not approved. After a second stamped `good morning`, propose served the distilled manifest (single llm node, section prompt verbatim, needs [llm], zero model calls) and Approve installed `.waku/plugins/greeter.so` (343808 bytes, compiled: true, replaced: false) — rehearsal passed with the bounded reasoning budget on the user's model. Trace evidence: 204 turn_start, greeter stamps 2, both successful with identical collapsed signature `llm`. Small-n caveat: the reasoning measurement rests on one rehearsal plus the greeting turns, all non-empty; a per-model empty-text rate vs the off baseline is still open. Stage B (self-knowledge fallthrough around loop-only `self_inventory`) not yet run.
L23: Live falsification stage B (2026-12-13, same dashboard session): `self-knowledge` is BUILT-IN, so Propose first required COPY TO MY SKILLS (user-spotted prerequisite; `greeter` was already a user skill) — the copy verified byte-identical (sha256 4b435d92…), so the body-hash stamps still voted. Three stamped executions @08B54439CBBD906D: `llm>tool:self_inventory>llm` x2 (original session + a fresh-context session; the in-session repeat answered from the previous report with signature `llm` and is the divergent one). Exact consensus on the self_inventory signature exists, but translation refuses the loop-only step; the aligned fallback finds no candidate (the divergent execution shares only a len-1 subsequence, and the identical pair is the excluded exact signature); router induction has no translatable cluster. Propose therefore fell through to the bounded model redraft live: 3 `skill_graph` calls (the loop maximum: initial + 2 redrafts; ~75s perceived on the free model), ending in a model draft. That draft was NOT approved: it is a lone llm node whose prompt instructs calling `self_inventory`/`run_graph` it cannot call (needs []), so approving would install a plugin that answers setup questions from memory — exactly what the skill forbids. Verdict: the fallthrough is honest and the loop-only refusal chain holds end-to-end live (the named refusal reasons stay internal — the UI exposes only the fallthrough source; unit pins cover the reasons).
L24: User: "segundo, vamos a empezar el slice aparcado" — scoped from the explorer map (self_inventory ready-to-bind; list_events needs a DbConn-free seam; engram_mem_search is MCP and needs connect-in-worker+allowlist+env hygiene). User approved the minimal subset: `self_inventory` only (ask_user_choice, 2026-12-13), `run_graph` excluded per L18. Scoped as S16/T16; implementation delegated as one bounded writer unit with test-first pins (catalog/registry drift, distillation translation of the stage-B signature, plugin execution, rehearsal threading).
L25: T16 committed 6be51db (S16). `self_inventory` joined `skillToolNames` and the `buildWorkerTools` registry via the same `makeSelfInventoryTool` factory the loop registers; settings/bundled/MCP-presence thread through `pluginRunHeadless`/`pluginTaskRunner` and the approve rehearsal (same binding both paths; presence derived parent-side by name only, worker subprocesses pass explicit empty presence and connect nothing); the draft prompt now derives its tool list from the catalog. No generator change (template v3, golden intact). Independent verification (Risk item 2: REJECT, then cleared) caught two blockers the worker pins missed, both fixed parent-side test-first: (V4) a no-arg distilled tool step emitted `inKeys=[]`, leaving the previous outKey dead, so the recorded stage-B signature still fell through at the S11 gate — the source key is now always declared, pinned on the literal recorded shape (`args {}`, `inKeys [out1]`); (V7) the in-process chat path (`headlessSkillRun` via `wireMemory`) ran with default settings/empty presence and would misname the store/brain lines — it now threads the wired agent's settings and registry-derived presence. Full `make nim-test` EXIT=0, 2499 OK / 0 FAILED; RDD assess medium/under_budget reviewDue=false. Remaining loop-only reads (`list_events`, `engram_mem_search`) stay out, each needing its own seam decision. Live stage C (re-propose `self-knowledge`, expect instant distilled tool node) pending.
L26: Live falsification stage C (2026-12-13, binary at 6be51db): repropose of `self-knowledge` served the distilled manifest instantly (`llm1 -> tool_self_inventory_2 args {section:{{out1}}} inKeys [out1] -> llm3` with generic prompt, no `##` sections in the body), and Approve was REFUSED at rehearsal (answered nothing; install removed, no `.so` left). Diagnosis by code trace: the recorded executions called `self_inventory` with a constant `section` arg; distillation templates every arg from the previous outKey (values are never recorded, S10), so llm1 prose became the section value; the factory includes no section for an unrecognized value (its own comment claims unknown reports all three — the code reports none), the tool text came back empty, and the generated tool node treats empty text as node failure, aborting before llm3. The S6 gate protected the user from installing the degraded plugin. User chose to attack the S10 root (constant-arg literalization design) over the factory one-liner; scoped next as S17/T17 pending the literalization predicate decision.
L27: User approved the closed-shape predicate (ask_user_choice, 2026-12-13): strings 1-32 chars over [A-Za-z0-9_.-] plus identical number/bool scalars literalize when identical across the whole cluster; everything else templates as today. Scoped as S17/T17, delegated as one bounded writer unit on `skilldistill.nim` + its suite only.
L28: T17 committed 4e1a88e (S17). Harvest captures only closed-shape candidates (strings 1..32 over [A-Za-z0-9_.-], number/bool scalars); a key literalizes iff identical in every clustered execution (exact fold and aligned greedy-embedding fold share the intersection), otherwise templates as S10; signatures remain keys-only and `inKeys` always declares the source key. Independent verification (Risk item 2) PASS with no blockers (predicate exactness, unanimity traced on both paths, rescoped pins honest, router flow, degenerate refusal). Full `make nim-test` EXIT=0, 2510 OK / 0 FAILED; RDD assess medium/under_budget reviewDue=false. Dashboard distill pin rescoped parent-side (varying `secret-t1`/`secret-t2` per turn). Live stage C2 pending: rebuild + repropose `self-knowledge` (expect literal `section`) + approve rehearsal with full inventory.
L29: Live falsification stage C2 PASS (2026-12-13, binary at 4e1a88e): repropose served the distilled manifest instantly with the literal `args {section:"all"}` on `tool_self_inventory_2`; Approve rehearsed the full graph (llm1 -> real inventory -> llm3) and installed `.waku/plugins/self-knowledge.so` (367888 bytes + marker, compiled: true). The next chat inventory question was answered by the installed plugin itself: trace carries `skill self-knowledge mode=worker reason=""` plus cost `kind=skill:self-knowledge in=1011 out=1313` — the in-process `headlessSkillRun` path (V7 threading) exercised live, tokens booked to the skill ledger line. Loop-only shortcut answers from session context, seen in stage B, no longer apply to this skill: matched turns route to the compiled graph. Falsification chain complete: stage A (llm-only distillation + install), stage B (loop-only refusal + honest fallthrough), stage C (S16 tool node served, S6 refusal on empty inventory), stage C2 (S17 literal arg, rehearsal + install + live worker-mode answer). Remaining welcomed items unchanged: `list_events` (DbConn-free seam) and `engram_mem_search` (MCP worker seam) as future slices; `run_graph` excluded per L18.
L30: Live second sample (2026-12-13): the variant question «¿Qué grafos tienes disponibles?» was answered by the LOOP, not the installed plugin (trace: no `skills` stamp, no `skill`/`cost` events; the loop called `self_inventory` with `section="graphs"` itself and answered from the 26-graph inventory). Cause: the variant shares only 1 scorer token with the `self-knowledge` description (`grafos`; `disponibles` != `dispones`), below the >=2 match threshold, so `skillTurn`'s chosen set is empty and the text path answers — the same threshold falsified live in stage A (`hello`). Full-match prompts still route to the plugin (stage C2). The matcher remains exact-token; stemming is a known future limitation, out of scope here.
L31: Live second plugin sample (2026-12-13): the full-match question «¿Qué herramientas tienes disponibles? ¿Qué skills y grafos dispones?» in a fresh session WAS answered by the installed plugin (trace: stamp `self-knowledge@08B54439CBBD906D`, `skill mode=worker reason=""`, cost `kind=skill:self-knowledge in=1011 out=2054`; the waterfall's `full_agent` duration is the triage frame node hosting the seam, plugin tokens book via the cost event, not loop tool rows). Contrast pair complete: full-match prompts route to the compiled graph (two samples), 1-token variants fall to the loop (L30) or no-load (stage A). The selection quality problem is the exact-token scorer, and replacing/refining it is the next scoped slice.
L32: User chose the unified-decision direction over stemming/trigram (ask_user_choice) after evaluating Cloudflare Clef-2 (multimodal decision model on Qwen4-35B-A3B BF16, Apache-2.0, one-pass choice probabilities over typed questions — the right interface, the wrong body: ~70GB CUDA/Python cannot embed in the local-first Nim binary, and the hosted Jev/SystemOne API contradicts the local-first default; tracked only as a future optional provider behind the same seam). Approved design: one smallModel decision per turn (route+skill+retrieve), shared via per-turn cache, recorded on `turn_start`, per-field deterministic fallback. Scoped as S18/T18a/T18b; implementation pending go-ahead. Stemming remains a possible later refinement of the fallback scorer, not this slice.
L33: T18a+T18b committed 45f0c09 (S18). One metered `decision` small-model call per wired turn (computed in `respond`, message-keyed per-turn cache shared by retrieve/skillsFor/skillStamps/skillTurn/researchNames and the triage binder adapter), per-field fail-open to today's gate/classify/scorer; resolved `{route,skill,retrieve,source}` recorded on `turn_start` (absent unwired), stamps keep the S8 format so distillation harvest is untouched; triage `decision_gate` jumps over classify only when the route resolved and is offered (no engine change, `plugins.nim` untouched, default topology unchanged); observability prefers recorded stamps, then recorded decision, then historic recompute. Independent verification (Risk item 3) PASS with no blockers V1-V8; minors noted: `/triage` slash-path decision unmetered, enumeration-exception double-call (pre-existing hazard class), fallback-turn research narrowing drift. Full `make nim-test` EXIT=0, 2537 OK / 0 FAILED; RDD assess medium/under_budget reviewDue=false. Live falsification pending: the 1-token variant question should now route to the plugin via the decision.
L34: Live falsification of S18, sample 1 (2026-12-13, binary 45f0c09): the variant question «¿Qué grafos tienes disponibles?» produced exactly one metered `decision` call (ledger + trace `llm kind=decision` replayed right after `turn_start`), recorded decision `{route:null, skill:null, retrieve:null, source:"fallback"}`, `decision_gate` undecided -> classify ran its own call and itself fail-opened (`no JSON`), gate ran its own call, and the loop answered correctly. Seam mechanics verified live end-to-end; decision QUALITY on the free small model failed this sample (600-out cap reached, no parseable fields — prompt reuses `triagePromptFor` wholesale with an appended override, and reasoning may eat the cap; classify's own 600-cap call also failed parse this turn). Retry pending to separate model variance from prompt/cap design; if consistent, next iteration is a standalone decision prompt with JSON-only instruction last and reasoning off (mechanical classification, cf. S15 router precedent).
L35: S18 live samples 2-3 (2026-12-13): full-match question (13:49Z) recorded decision `{route:null, skill:self-knowledge, retrieve:null, source:"fallback"}` with stamp, then `skill mode=worker` + skill cost — the plugin answered via the deterministic scorer fallback path, regression intact under the seam. Variant question (13:51Z) recorded all-null fallback, no stamp; classify parsed this time (`full: requires capability lookup`), gate ran, loop answered with its own `self_inventory` call. Decision parse failed on fields in 2/2 samples (600-out cap reached both times; classify also cap-failed in sample 1): consistent with prompt/cap design (wholesale `triagePromptFor` reuse + appended override, reasoning eating the 600 cap), not mere variance. Next iteration scoped as T19 pending go-ahead: standalone decision prompt (JSON-only instruction last, closed field set), reasoning off for the decision call (mechanical classification, S15 router precedent), raised cap; then re-falsify the same contrast pair.
L36: T19 implemented parent-inline from the L34/L35 diagnosis: standalone decision prompt (decision schema first and last, quick/full guidance mirrored, agent legend via the extracted `routeLegendFor` — `triagePromptFor` output byte-identical by construction), reasoning disabled on the decision call (mechanical classification, S15 router precedent), cap 600->1200. RED first (new pin: reasoning/cap/prompt shape), then GREEN: test_memory_live 64 OK, workflows/app/triage_filter/dashboard neighbors green. Live re-falsification of the contrast pair pending (rebuild + dashboard).
L37: Live re-falsification after T19 (2026-12-13, binary 3596c4a) PASS for the seam: both contrast questions recorded `source:"decision"` with all fields resolved (variant: route full chosen by `decision_gate`, gate `retrieve` with no own calls, plugin answered `mode=worker` cost 1011in/2022out; full-match: same decision shape, plugin ran but answered nothing after burning its 4096 cap, declined `mode=text` reason "the skill answered nothing", and the loop rescued with its own `self_inventory` call — S15b decline working as designed). Decision output collapsed from cap-saturated 600 to 21 tokens with reasoning off. Pre-T19 the same pair resolved 0 fields in 2 samples; the prompt/cap iteration is live-validated. Remaining flake is the generated-llm empty-reply class on the free model (pre-existing S15/S6 territory), not the seam.
L38: One more live sample (2026-12-13): the variant question repeated post-T19 again resolved fully via the decision (`source:"decision"`, skill stamp present, 21-out decision call, no classify/gate calls) and the plugin answered (`mode=worker`, cost 995in/1231out). Post-T19 tally: decision fields resolved 3/3 turns; plugin answered 2/3 (one empty-reply decline rescued by the loop, L37). The seam's routing is consistent; remaining variance is the generated-llm empty-reply class only.
L39: User: "vamos a tirar por engram_mem_search" — seam decided by ask_user_choice: hybrid (in-process paths reuse the loop's connected filtered tool; the worker subprocess spawns one filtered `engram`/`mem_search` connection at startup) with a scrubbed child env (PATH+HOME plus the spec's own env). Scoped as S19/T20; no `list_events`, no other MCP tool, `run_graph` still excluded per L18.
L41: User: "vamos ahora con otra herramienta" — the remaining loop-only read is `list_events`. Seam decided by ask_user_question after a live spike proved db_connector has no URI read-only open: ICS read in the worker (home-based factory variant, Google merge kept identical) over sqlite-query_only and parent-bound in-process-only. Scoped as S20/T21.
L42: T21 committed 56e8c12 (S20). One shared `makeListEventsToolWith` factory (single Tool literal): the loop binds the db local source as today, `buildWorkerTools` binds `makeListEventsToolFromHome` — `icsLocalEvents` parses `home/calendar.ics` with `localEvents`' exact window/order/limit/framing and the Google half (token gate, fetch/clock seams threaded with live defaults through worker_plugin/brief) composes identically, Checked-line honesty preserved. No DbConn on the worker path (single-writer intact); catalog + distillation admit `list_events`, refusal examples moved to `run_graph` (still excluded per L18), dashboard fallthrough fixture swapped likewise. RED first in five suites, then GREEN core + neighbors; full `make nim-test` EXIT=0, 2547 OK. Independent verification (Risk item 2) PASS V1-V8, no blockers (minors: date-only/non-canonical ICS window edge, foreign-ICS framing degradation, unpinned ICS limit clamp — the clamp/finish-only pins added parent-side and re-run green; redundant-import warnings cosmetic). RDD assess medium/under_budget, reviewDue=false. All read-only loop-only tools now admitted (`self_inventory` S16, `engram_mem_search` S19, `list_events` S20); `run_graph` remains excluded per L18. Live falsification pending: rebuild + dashboard, a skill whose graph calls `list_events` distilled/rehearsed/installed answering in worker mode.
L43: User: "adelante" — go ahead with the next read-only candidate from the S20 inventory: `github_read` (gh allowlist factory exists; needs ghEnabled/ghRepo/runner threading like the gmail pair). Scoped as S21/T22.
L44: T22 committed 6d9aada (S21). `github_read` binds in the subset iff `ghEnabled` — the exact loop factory (`makeGithubTool(ghRun, ghRepo)`, allowlist verbs refused factory-side, `--repo` default from settings) threaded through subprocess plugin+brief, approve rehearsal (new `DashboardDeps.ghRun` seam, nil resolves live; gate+repo derived from box settings only) and the `headlessSkillRun` snapshot, which now also passes `settings.gmail` so the in-process path binds the same subset as rehearsal/subprocess (pre-S21 asymmetry closed). No credential threaded — `gh` keeps its own auth. Catalog/drift and distillation admit the name; "pr list" templates under S17 (space), pinned honestly. RED first (compile + assert), then GREEN core+neighbors; full `make nim-test` EXIT=0, 2551 OK. Independent verification (Risk item 2) PASS V1-V8, no blockers (minors: nil-runner guard is seam-level not factory-level — all live paths guarded/defaulted; gh child env inheritance is status-quo-identical to the loop, bounded by the same ghTool opt-in). RDD assess medium/under_budget, reviewDue=false. Live falsification pending: rebuild + dashboard, a skill whose graph calls `github_read` with WAKU_GH_TOOL on rehearsed/installed answering in worker mode.
L45: User: "ok, vamos a por la siguiente" — next read-only candidate after `github_read`: `gitlab_read`. Scoped as S22/T23 with the loop's own gate (gitlabTool flag or token present) read off the settings snapshot the worker binding already receives.
L46: User: "por ahora solo GET" — `browse_navigate` worker admission is GET-only for now (no form submission, no non-GET). Explorer map raised one open doubt: session persistence writes/deletes `<home>/browse_sessions` from the worker process; prudent default (no save/prune in the worker variant) recorded in S23 pending the user's ruling on return. Experimental gate follows the loop (settings snapshot), unlike fetch_url's unconditional worker precedent.
L48: T24 committed d82680f (S23). `makeBrowseNavigateTool(fetch, home, getOnly=false)`: worker schema drops method/body, tool+driver refuse non-GET/body before load/fetch (live seam coercion never relied on; redirects can never become POST), loop default byte-equivalent and its POST/303 pins unchanged. Worker binds `liveBrowseFetch` (DNS SSRF guard retained; adaptSearchFetch never bound on worker paths) iff snapshot `settings.experimental`, seam threaded with live defaults + `DashboardDeps.browseFetch` (nil->live). Persistence: worker variant `persist=false` — no save, no prune, no dir creation (pinned), jar loads read-only — the OPEN DOUBT from L46 stands for the user's ruling on return (flip is one flag); the independent verifier judged persist=false safe to ship meanwhile. Catalog/drift (experimental snapshot) + distill admit (url templated). RED first, then GREEN core+neighbors; full `make nim-test` EXIT=0, 2561 OK. Independent verification (Risk item 2) PASS V1-V8, no blockers (minors: injected adaptSearchFetch would lose DNS guard — host/test-only, loop-precedent contract; headless has no browseFetch injection channel, live default production-correct; recorded-POST refusal strings flow as outKey text per pre-existing factory-refusal class, no fetch occurs). RDD assess medium/under_budget, reviewDue=false. Live falsification pending: rebuild + dashboard, a skill whose graph calls `browse_navigate` GET-only with experimental on rehearsed/installed answering in worker mode.
L49: User ruling on return (ask_user_choice): browse worker sessions PERSIST like the loop. Flip committed 4c929e0: tool call no longer passes persist=false (driver default true), descriptions/comments updated, persistence pins inverted in test_browse_session/test_registry/test_dashboard (RED observed, then GREEN; full suite EXIT=0, 2561 OK). Bounded re-verification of the flip PASS V1-V3/V5 with one doc-only REJECT (stale browseInSession docstring worker clause) fixed parent-side and re-run green. RDD assess medium/not-due.
L50: Build fix 75c146f (user-reported: "al compilar da un error"): `make nim-build` rejected dashboard.nim's rehearsal seam if-expressions (plain nimcall live adapters vs closure seam fields) though `nim c` tests tolerated them; the three live adapters are now wrapped in typed closure literals. `make nim-build` EXIT=0, test_dashboard green under both compilers.
L47: T23 committed 060e502 (S22). `gitlab_read` binds iff the settings snapshot has `gitlabTool` or a present token (loop gate parity incl. strip), url/token/project from that snapshot via the `gitlabGet` seam threaded through plugin/brief with live defaults; rehearsal gains `DashboardDeps.gitlabGet` (nil resolves live) and gate-off/gate-on pins mirror S21. No token channel added (subprocess loads own settings; token never serialized). RED first, then GREEN core+neighbors; full `make nim-test` EXIT=0, 2555 OK. Independent verification (Risk item 2) PASS V1-V8, no blockers (minors: duplicate dashboard import removed parent-side; flag-only empty-token worker execution traced/loop-pinned, same factory). RDD assess medium/under_budget, reviewDue=false. Live falsification pending: rebuild + dashboard, a skill whose graph calls `gitlab_read` with GitLab settings on rehearsed/installed answering in worker mode.
L40: T20 committed 8ca80ac (S19). `engramSearchTools` spawns only the stdio `engram` spec through the scrubbed-env factory (`mcpScrubbedEnv`: parent PATH/HOME + spec env, no merge on that path) and keeps only `mem_search`; `buildWorkerTools` registers a supplied `mcpTools` entry iff its name is exactly `engram_mem_search` (near-miss and write tools pinned refused); `runWorkerCmd` supplies the filtered spawn for plugin and brief, in-process paths reuse the loop's filtered tool unchanged; catalog + distillation admit by the shared check. RED first in all four owning suites, then GREEN (skillgraph/registry/mcp/skilldistill + neighbors); full `make nim-test` EXIT=0, 2542 OK. Independent verification (Risk item 2) PASS V1-V8 with minors (stale header wording and two pin gaps fixed parent-side, targeted re-runs green; eager-once spawn on a dying task line noted, waste only). RDD assess medium/under_budget, reviewDue=false. Remaining loop-only read: `list_events` only (`run_graph` excluded per L18). Live falsification pending: rebuild + dashboard, a skill whose graph calls `engram_mem_search` distilled/rehearsed/installed and answering in worker mode.
