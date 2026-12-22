## The dashboard seam types every submodule shares: the injected
## function shapes, `WakuBox`, `DashboardDeps` and the prepared-server
## records. Moved verbatim out of `dashboard.nim` (module-split
## slice 1); `dashboard.nim` imports and re-exports this module so
## `import dashboard` keeps every name it had. Slice 2 added the
## two payload field readers at the end (`jsonStr`/`jsonBool`):
## every submodule reads payloads through them, and the DAG
## gives them no lower home.

import std/json
import std/net
import std/tables
import std/strutils

import ../app
import ../arena
import ../catalog
import ../factstore
import ../github
import ../gitlab
import ../integrations
import ../memory_arena
import ../providers
import ../search
import ../turn_evals

type
  ChatFn* = proc(message: string): JsonNode {.closure.}
    ## One non-streaming turn (`chat`): the final done payload.
  ChatStreamFn* = proc(message: string, emit: SseEmit) {.closure.}
    ## One streaming turn (`chat_stream`): harness events, then done.
  GraphStreamFn* = proc(payload: JsonNode, emit: SseEmit) {.closure.}
    ## One graph workflow run (`graph_stream`): node events, then done.
  VoiceFn* = proc(raw: string): JsonNode {.closure.}
    ## Speech-to-text over the raw audio blob (`transcribe_audio`).
  SessionFn* = proc(payload: JsonNode): JsonNode {.closure.}
    ## The agent-touching half of `session_action` (new/switch against
    ## the live `Waku`); history stays a direct db read.
  RaceFn* = arena.RaceFn
    ## One model race behind `/api/compare/stream` (nil until a harness
    ## runner exists — the honest done error, like the unwired graph).
  JudgeFn* = arena.JudgeFn
    ## One referee grade behind `regrade` and judged races (nil until a
    ## judge backend exists).
  MemoryRunFn* = memory_arena.MemoryRunFn
    ## One memory race behind `/api/memory-arena/stream` (nil until a
    ## harness runner exists — the honest done error, like the rest).
  JudgmentRaceFn* = memory_arena.JudgmentRaceFn
    ## One judgment race behind `/api/judgment-arena/stream` (nil until
    ## a judge runner exists).
  TurnJudgeCallFn* = turn_evals.JudgeCallFn
    ## One turn-judge model call behind `POST /api/turn-evals/judge`.
    ## The live path wires the small model of the provider in use
    ## (`makeLiveTurnJudge`); nil is the in-process deps case
    ## (validate-only callers), where the route answers the honest
    ## error instead of a 500.
  SkillGraphDraftFn* = turn_evals.JudgeCallFn
    ## One model call behind `skill_graph_propose`: the prompt carries the
    ## skill's SKILL.md and the schema, the answer's `text` is the draft
    ## graph. The same shape as the turn judge's call because it asks a
    ## backend the same thing — one prompt in, the answer out — and only
    ## `text` is read here. Nil answers the honest error, like the judge
    ## route: a deployment that has not wired a model backend must say so,
    ## never compile a guess.
  HostedListFn* = memory_arena.HostedListFn
    ## One hosted store's facts behind `/api/memory-arena/stores`.
  HostedWipeFn* = memory_arena.HostedWipeFn
    ## One hosted partition wipe behind `/api/memory-arena/clean`.
  RevealProbeFn* = proc(name: string): bool {.closure.}
    ## `shutil.which` seam: is this editor CLI on PATH?
  RevealOpenFn* = proc(argv: seq[string]) {.closure.}
    ## `subprocess.run` seam: open/reveal one path.
  PortTakenFn* = proc(port: int): bool {.closure.}
    ## Port-walk probe: is this port busy? Nil means the real bind probe.
  GatewayHook* = proc() {.closure.}
    ## Gateway supervisor lifecycle (`reconcile` at startup, `shutdown`
    ## at exit). Nil is a no-op: gateway runners arrive later.
  ServeFn* = proc(srv: var DashboardServer) {.closure.}
    ## The blocking accept loop. Nil means the stdlib socket loop below;
    ## tests inject a stub that captures host/port and returns.

  StaticAsset* = tuple[name, body: string]
    ## One `data/static/` file frozen into the executable: its
    ## checkout-relative name (always `/`-separated, so a Windows build
    ## looks up the same keys) and its exact bytes. Built by the
    ## compile-time walk in the embed section.

  WakuBox* = ref object
    ## Everything a live turn needs, plus the agent once built.
    providers*: seq[Provider]
    dotenvPath*: string
    settings*: Settings
    waku*: Waku
    built*: bool
    buildError*: string
    sessionId*: string
      ## The conversation thread this box owns, when it is not the
      ## dashboard's: a supervised gateway answers as its own gateway
      ## (`session_id="telegram"`, Python's `GatewayAgentRunner` pair).
      ## Empty means the `dashboard-<stamp>` thread of a browser chat.
    apiKey*: string
      ## `WAKU_API_KEY` out of the dashboard's own env table, so a
      ## gateway turn reads the same key the panel saves (the process
      ## environment is not mutated by a save). Empty means `os.getenv`,
      ## which is what a browser chat has always used.

  DashboardDeps* = object
    ## Everything the handlers read, injected so tests stay offline.
    home*: string
      ## `WAKU_HOME`: usage ledger, traces, state.db.
    staticDir*: string
      ## A `data/static/` checkout served from disk; `""` means
      ## there is none and the compile-time embed answers instead (a bare
      ## binary). Set by `findStaticDir`, injected by tests.
    provider*: string
    model*: string
    smallModel*: string
    baseUrl*: string
    apiKey*: string
    providers*: seq[Provider]
    env*: Table[string, string]
    fetch*: FetchFn
      ## Catalog fetch seam (stub in tests, live client later).
    today*: string
      ## `YYYY-MM-DD` trace file selector; "" means the local today.
    nowIso*: string
      ## `generated_at` override for deterministic tests; "" computes it.
    nowMs*: int64
      ## The clock the observability window reads, in unix millis; 0
      ## means now. Injectable so a pin can date a crafted trace.
    dotenvPath*: string
      ## The `.env` file settings/connections persist to; "" skips disk.
    hostOs*: string
      ## Platform for the reveal fallback; "" means the build host.
    box*: WakuBox
      ## The lazy browser agent behind the chat seams. Set by
      ## `buildDashboardDeps`; `serveDashboardCmd` rebinds the chat
      ## seams against the server's live env table through it.
    chatFn*: ChatFn
    chatStreamFn*: ChatStreamFn
    graphStreamFn*: GraphStreamFn
    voiceFn*: VoiceFn
    sessionFn*: SessionFn
    raceFn*: RaceFn
    judgeFn*: JudgeFn
    turnJudgeFn*: TurnJudgeCallFn
    skillGraphDraftFn*: SkillGraphDraftFn
    rehearsalClient*: LlmClient
      ## S6 rehearsal client: when set, approve rehearses the freshly
      ## installed plugin through it (tests inject a scripted client);
      ## when nil, rehearsal resolves the box's real client, and with
      ## none available it is skipped fail-open.
    capabilityClient*: LlmClient
      ## Phase 2 capability check seam: when set, session action
      ## `capability_check` uses it; when nil, the box's own client is
      ## resolved, and with none available the action answers honestly
      ## without running gh or writing the draft.
    ghRun*: GhRunner
      ## `gh` seam shared by capability_check/publish/reconcile and S21
      ## rehearsal: when set, those actions run through it (tests inject
      ## a recording); nil resolves the live runner at use time.
    gitlabGet*: GitlabGetFn
      ## S22 rehearsal GitLab seam, same pattern: nil resolves
      ## the live GET at rehearsal time.
    browseFetch*: BrowseFetchFn
      ## S23 rehearsal browse seam, same pattern: nil resolves
      ## the live single-hop fetch at rehearsal time.
    memoryRunFn*: MemoryRunFn
    judgmentRaceFn*: JudgmentRaceFn
    hostedListFn*: HostedListFn
    hostedWipeFn*: HostedWipeFn
    judgmentSuites*: JsonNode
      ## The judgment cases for the picker + race validation (empty until
      ## the `judgment_cases` port lands — unknown suites stay honest).
    memoryExample*: string
      ## The shipped probe fixture (`evals/memory_arena.json` in a
      ## checkout, "" in a bare binary — then `available: false`, like
      ## the pip wheel that never shipped `evals/`).
    revealProbe*: RevealProbeFn
    revealOpen*: RevealOpenFn
    store*: HealthStore
      ## Connection health, lazily created per home when nil.
    facts*: FactStore
      ## Where the memory page reads and writes facts. Nil means "ask the
      ## env", exactly like the agent does — one selector, so a page load
      ## and a turn can never disagree about where the facts live. Tests
      ## inject the stateful fake (`tests/factstore_fakes.nim`) rather than
      ## standing up a hosted service.
    probes*: Table[string, ProbeFn]
      ## Injected connection tests (5d2 pattern); missing means untested.
    providerProbe*: ProbeFn
      ## The provider-key probe for `/api/providers` saves.
    rebuild*: AgentRebuildFn
    gatewayReload*: GatewayReloadFn
    gatewayStatus*: GatewayStatusFn

  WsPushClient* = object
    ## One registered push socket: its transport, the partial-frame
    ## buffer, and the cadences `wsTick` paces on. `cursor`/`hasCursor`
    ## mirror the `/api/events` poll cursor, server-side.
    sock*: Socket
    buffer*: string
    cursor*: int
    hasCursor*: bool
    lastSeenMs*: int64
      ## Last inbound frame (any kind); the pong window reaps on it.
    lastPingMs*: int64
    lastDirtyMs*: int64
    lastEventMs*: int64

  DashboardServer* = object
    ## One prepared dashboard: where it serves and with what deps.
    host*: string
    port*: int
    deps*: DashboardDeps
    wsClients*: seq[WsPushClient]
      ## Push sockets registered by upgrade. Both serve loops tick
      ## them (`defaultServe` and the gateway rig's multiplex pass).

proc jsonStr*(node: JsonNode): string =
  ## A payload string field; anything non-string reads as absent.
  if node.kind == JString: node.getStr() else: ""

proc jsonBool*(node: JsonNode): bool =
  ## A payload toggle: JSON bool, or `"1"`/`"true"`/`"yes"` text.
  ## Absent (or anything else) means off — turning a toggle OFF sends
  ## `""`, which is falsy, so only presence-plus-content enables.
  if node.kind == JBool:
    node.getBool()
  elif node.kind == JString:
    node.getStr().strip() in ["1", "true", "yes"]
  else:
    false
