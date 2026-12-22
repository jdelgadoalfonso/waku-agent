## Waku CLI entry point — Nim port, phase 4.
##
## Port target: the `waku/__main__.py` command dispatch. `connections` was
## phase 0c; phase 4e wires `chat` (default, the REPL), `brief` and
## `gather` against a real app (settings → providers → client → db);
## phase 5a wires `skill install` and `skill export`; phase 8b wires
## `dashboard` to the server loop (in-process callers validate only, so
## the dispatch test stays green without blocking on a socket). Phase 7d2
## wires the four gateway commands (`telegram`, `discord`, `whatsapp`,
## `voice`) to their real loops over one real agent each. Phase 15
## (`evals turns`) prints the turn-eval table from this home's traces
## and ledger, offline and with no client built. `connect` runs both
## sign-ins (Google loopback OAuth and Waku Memory over the MCP bridge).
##
## Exit codes follow Python: unknown command → 1 with the usage text.
## One deliberate divergence: `--help`/`--version` exit 0 (Unix
## convention; Python has no such flags, so bare `waku --help` there is
## usage+1). Every name in `cliCommands` has a real handler, so there is
## no known-but-unported stub left.
##
## `--role worker --agent <name>` is the child half of the delegation
## contract (`delegation.nim`, slice 2b): one task line on stdin, child
## lines on stdout, and no runtime data. It builds `buildWorkerApp`
## (settings, client, silent tracer) and runs the gather with
## `writeDraft = false`, so it opens no `state.db` and files no outbox
## copy: the orchestrator owns the turn's trace, ledger and draft, and a
## worker that wrote too would split one turn across two processes.
## The task line may also name the model that worker must run on (T19):
## the override reaches the gather's single synthesis call and the
## `cost` line it reports, and an absent key inherits the parent's model.

import std/httpclient
import std/json
import std/os
import std/strutils
import std/syncio
import std/tables
import std/times

when defined(wakuStyle):
  import std/terminal

import ./a2a
import ./apple
import ./brief
import ./capability_requests
import ./cli
import ./client
import ./config
import ./connect
import ./dashboard
import ./observability
import ./db
import ./delegate
import ./delegation
import ./discord
import ./experimental
import ./gather
import ./gateway
import ./github
import ./gitlab
import ./gmail
import ./google_auth
import ./graph/hostfns
import ./graph/plugins
import ./graph/skillgen
import ./graph/skillgraph
import ./http
import ./integrations
import ./key_locations
import ./mcp
import ./memory_live
import ./providers
import ./registry
import ./schedule
import ./search
import ./skills
import ./style
import ./telegram
import ./trace
import ./triage
import ./voice
import ./voiceio
import ./whatsapp
import ./wire
import ./worker_brief
import ./worker_gather
import ./worker_graph_builder
import ./workertools
import ./workers

proc declaredVersion(manifest: string): string {.noSideEffect.} =
  ## The `version = "..."` value in a nimble manifest, read the way nimble
  ## reads it: the first `version` key, with its quotes stripped. Raises
  ## when the manifest declares no quoted version, because a build that
  ## cannot find the version should stop here rather than ship a blank
  ## `--version`.
  for line in manifest.splitLines():
    let text = line.strip()
    if not text.startsWith("version"):
      continue
    let first = text.find('"')
    let last = text.rfind('"')
    if first < 0 or last <= first:
      raise newException(ValueError, "no quoted version in: " & text)
    return text[first + 1 ..< last]
  raise newException(ValueError, "waku.nimble declares no version")

const
  nimbleManifest = staticRead("../waku.nimble")
    ## The package manifest, read while the compiler runs. Phase 9a-2 put
    ## the one editable version number in that file and made this module
    ## read it, so the binary and `nimble` read the same line instead of
    ## two literals a human had to keep equal. A build therefore needs the
    ## manifest beside `src/`, the same checkout the dashboard embed needs.
  version* = declaredVersion(nimbleManifest)
    ## What `waku --version` prints, taken from `waku.nimble`. The manifest
    ## keeps the literal because nimble also reads that file where `src/`
    ## is not beside it, and because nimble refreshes what it read from a
    ## manifest only when the manifest itself changes.
  cliCommands* = [
    "chat", "dashboard", "connections", "connect", "mcp", "voice",
    "telegram", "discord", "whatsapp", "brief", "gather", "skill",
    "evals", "capability-request",
  ]

  telegramMissingTokenLine = "Set TELEGRAM_BOT_TOKEN in .env " &
    "(message @BotFather to create a bot)."
    ## `telegram.py::main`'s `SystemExit`, verbatim. The dispatch owns
    ## this copy (and WhatsApp's four below) because those gateway
    ## modules have no such line; Discord's lives next to its starter as
    ## `discordMissingTokenLine`, where 7b put it.
  whatsappSetupLines: array[4, tuple[name, line: string]] = [
    # `whatsapp.py::main`'s four `SystemExit`s, verbatim and in Python's
    # order, which checks them one by one and exits on the first gap.
    ("WHATSAPP_TOKEN", "Set WHATSAPP_TOKEN in .env (Meta Cloud API access " &
      "token). See waku/gateway/whatsapp.py docstring for setup " &
      "instructions."),
    ("WHATSAPP_PHONE_NUMBER_ID", "Set WHATSAPP_PHONE_NUMBER_ID in .env " &
      "(from WhatsApp > Getting Started page)."),
    ("WHATSAPP_VERIFY_TOKEN", "Set WHATSAPP_VERIFY_TOKEN in .env (any " &
      "random string you'll enter in Meta's dashboard)."),
    ("WHATSAPP_APP_SECRET", "Set WHATSAPP_APP_SECRET in .env (from your " &
      "app's Settings → Basic → App Secret). This is required to verify " &
      "webhook signatures — without it, anyone who finds your webhook " &
      "URL can forge requests and drive the agent.")
  ]

proc findProvidersToml*(): string =
  ## Locate the provider registry, trying the caller's working directory
  ## first (repo checkout layout) and the binary directory last.
  ## Returns `""` when no candidate exists.
  ##
  ## The master lives in `data/` at the repo root because both halves read it:
  ## `data/providers.toml` in a checkout, and a copy beside the binary for a
  ## packaged install. There is no `waku/providers.toml` in the tree any more,
  ## so no candidate names that path.
  for candidate in ["data/providers.toml", "../data/providers.toml",
                    "../../data/providers.toml"]:
    if fileExists(candidate):
      return candidate
  let besideBin = getAppDir() / "providers.toml"
  if fileExists(besideBin):
    return besideBin
  return ""

proc processEnv(): Table[string, string] =
  ## The process environment as a `Table`, which is how every gateway
  ## seam takes it (never `os.environ` inside a module — 7a's rule).
  ## Read once per command, after the `.env` is loaded.
  result = initTable[string, string]()
  for key, value in envPairs():
    result[key] = value

proc runConnections*(): int =
  ## List every integration and its stored health, like
  ## `waku/integrations.py` `cli_main` in plain text (the Nim CLI has no
  ## rich): a stored ERROR on a configured row exits 1, else 0. A missing
  ## registry exits 1 (Nim reads `providers.toml`; Python reads the
  ## compiled `PROVIDERS`). No probes run here — health is read, never
  ## tested, so this stays offline.
  discard loadDotenv()
  let registryPath = findProvidersToml()
  if registryPath.len == 0:
    stderr.writeLine "providers.toml not found from " & getCurrentDir() &
      " upward or beside the binary"
    return 1
  let rows = loadProviders(registryPath)
  # The connections registry, on the other hand, is data too (T4c-2), and a
  # listing built from an empty one would say "no connections available"
  # about a file somebody has to put back: refuse instead, in one line, the
  # way the missing provider registry above does.
  if integrationRegistryError.len > 0:
    stderr.writeLine integrationRegistryError
    return 1
  let store = newHealthStore(loadSettings().home)
  let code = cliMain(rows, processEnv(), hostOS, storeHealthFn(store), nil)
  # Where a model key was looked for, in the order
  # the places win (spec 013). Paths and yes-or-no
  # only: no value is printed.
  echo ""
  echo "Model key"
  let report = modelKeyLocations(getCurrentDir(), processEnv(),
    getHomeDir(), startupEnvNames, rows)
  for line in cliLines(report):
    echo "  " & line
  return code

proc writeHelp*() =
  ## Print the command list the full port will implement.
  echo "waku - local-first personal assistant (Nim port, phase 0)"
  echo ""
  echo "Usage: waku <command>"
  echo ""
  echo "Commands:"
  for cmd in cliCommands:
    echo "  " & cmd
  echo "  waku capability-request list|show <request-id>|reject <request-id>|check <request-id>|publish <request-id>|reconcile <request-id>|resolve <request-id>"
  echo ""
  echo "Roles: no flag = orchestrator; `--role worker --agent <name>` = worker."
  echo ""
  echo "Roles: the orchestrator is the default process (no flag; `--role orchestrator` is the same); `--role worker --agent <name>` runs one delegation headless."
  echo ""
  echo "Run 'waku --version' for the port version."

proc writeVersion*() =
  ## Print the port version.
  echo version

type
  CliSetup* = tuple[settings: Settings, client: LlmClient]
    ## What every command needs before it can build a `Waku`: the settings
    ## it runs under and the live client for the provider they name. No
    ## connection, no directory, no tracer — `buildCliApp` adds the full
    ## CLI app, `buildWorkerApp` stops at the silent minimum.

proc loadCliSetup*(dotenvStart = "", homeEnv = ""): CliSetup =
  ## The half of `buildCliApp` that touches no runtime data: env, settings,
  ## provider registry and the live client. Raises `ClientConfigError`
  ## (message holds the fix) before touching the network or the filesystem
  ## beyond the `.env` read.
  ## `homeEnv` names an env var that overrides `WAKU_HOME` for this
  ## agent only — `DISCORD_HOME`, the difference between "a bot in my
  ## community" and "my private assistant, exposed" (port of
  ## `discord.py::_build_agent`, which reloads settings and repoints
  ## `home`). Empty (the default) is the plain `WAKU_HOME` agent.
  let found = loadDotenv(dotenvStart)
  # Spec 013: a save goes where the next start reads
  # it first. With no folder .env, that is <home>/.env,
  # so a key pasted from the dashboard works from every
  # folder.
  let dotenvPath = if found.len > 0: found
                   else: envWriteTarget(processEnv(),
                     userHome = getHomeDir()).path
  var settings = loadSettings()
  if homeEnv.len > 0:
    let home = getEnv(homeEnv).strip()
    if home.len > 0:
      settings.home = home
  let registryPath = findProvidersToml()
  if registryPath.len == 0:
    raise newException(ClientConfigError,
      "providers.toml not found from " & getCurrentDir() &
      " upward or beside the binary")
  let rows = loadProviders(registryPath)
  let client = clientFor(settings, rows, getEnv("WAKU_API_KEY"),
                         dotenvPath)
  result = (settings: settings, client: client)

proc buildCliApp*(dotenvStart = "", homeEnv = ""): Waku =
  ## Everything a CLI command runs against: env, registry, live client,
  ## state db. `homeEnv` is forwarded to `loadCliSetup` (see there).
  let setup = loadCliSetup(dotenvStart, homeEnv)
  let db = connectDb(setup.settings.home)
  var w = newWaku(setup.settings, setup.client, db)
  w.tools = buildRegistry(db, setup.settings.home, setup.settings,
    liveSearchFetch, liveGhRun,
    livePiSeams(setup.settings.home, setup.settings.provider,
      setup.settings.model),
    liveAppleSeams(), w.facts, w.episodes,
    mcpRegistryTools(setup.settings.home, processEnv(),
      getTime().toUnix(), liveStdioFactory(), liveHttpPostFn()),
    browseFetch = liveBrowseFetch, capabilityClient = setup.client,
    capabilityModel = setup.settings.model,
    capabilityObserver = w.tracer.tracerEvent())
  # Step 3: the host table a plugin calls back into, built where the live
  # client and the tool registry exist (never on this stack frame — a
  # plugin keeps its address for the process's lifetime), then every
  # `.waku/plugins/*.so` loaded and registered as `plugin:<name>`.
  # `loadPluginGraphs` never raises: a bad library is one stderr line and
  # the CLI runs exactly as it does without it.
  w.hostFns = newHostTable(setup.client, w.tools, setup.settings.model)
  discard loadPluginGraphs(pluginDir(setup.settings.home), addr w.hostFns[])
  wireMemory(w, setup.settings, db, setup.client, bundledSkillDirs())
  # The always-triage door, through the one shared binder: the roster
  # comes from the runnable inventory (plus the builtin workers), every
  # offered route has a worker behind it, and a binder failure leaves
  # the seam nil so `respond` fails open to the plain loop.
  w.graphTurn = bindTriageTurn(w)
  return w

proc buildWorkerApp*(dotenvStart = ""): Waku =
  ## The worker's Waku (slice 9): settings, the live client and a silenced
  ## tracer — nothing that holds or writes runtime data. No `state.db`
  ## (so no schema, no migrations, no chat row), no tool registry, no
  ## plugins, no memory wiring: the orchestrator owns every write of a
  ## turn, and a worker that opened the store would touch the
  ## orchestrator's data just to answer one delegation. Raises
  ## `ClientConfigError` like `buildCliApp`, so a worker with no key still
  ## answers stderr and exit 1.
  let setup = loadCliSetup(dotenvStart)
  result = newWaku(setup.settings, setup.client)
  result.tracer.silent = true

proc runChat*(dotenvStart = ""): int =
  ## Default command: talk in the terminal.
  var w: Waku
  try:
    w = buildCliApp(dotenvStart)
  except ClientConfigError as exc:
    stderr.writeLine(exc.msg)
    return 1
  let renderer =
    when defined(wakuStyle): terminalRenderer(terminalWidth())
    else: plainRenderer()
  # The triage seam is re-bound on the live agent every turn, exactly
  # like the browser's chat seam: `bindTriageTurn` rebuilds the roster
  # from the live inventory before each `respond`, so a plugin installed
  # mid-chat is offered on the next turn. The startup seam `buildCliApp`
  # bound stays as the initial value.
  #
  # C2b: the scheduler rides that same per-turn hook, because `runRepl` has
  # no second seam into a turn. A due brief fires (and reschedules) after
  # the person's message and before the turn's model call, and each line
  # the gate answers speaks through the note channel the REPL already uses
  # for the observer's `tool ·` lines: a dim, two-space line, not a new
  # event kind. Off (`WAKU_EXPERIMENTAL`), this answers `@[]` before the
  # clock or the store is touched, so the default chat is byte for byte
  # the old one.
  proc beforeTurn(w: var Waku) {.closure.} =
    if w.settings.experimental:
      for line in tickIfDue(w.db, true, getTime().toUnix()):
        echo renderer.dim("  schedule · " & line)
    w.graphTurn = bindTriageTurn(w)
  runRepl(w, renderer, beforeTurn)
  return 0

proc runBriefCmd*(dotenvStart = ""): int =
  ## Morning briefing as a loop turn, filed to the outbox.
  var w: Waku
  try:
    w = buildCliApp(dotenvStart)
  except ClientConfigError as exc:
    stderr.writeLine(exc.msg)
    return 1
  let (reply, path) = runBrief(w)
  echo reply
  echo "saved to " & path
  return 0

proc runGatherCmd*(dotenvStart = ""): int =
  ## Morning briefing as a graph, filed to the outbox.
  var w: Waku
  try:
    w = buildCliApp(dotenvStart)
  except ClientConfigError as exc:
    stderr.writeLine(exc.msg)
    return 1
  echo "gathering — github, web, calendar and memory, together…"
  let state = runGather(w)
  let digest = state.jget("digest").getStr()
  echo if digest.len > 0: digest else: "(no digest — every source was empty)"
  if state.jget("draft_path").kind == JString:
    echo "saved to " & state["draft_path"].getStr()
  if state.jget("errors").kind == JObject:
    for node, err in pairs(state["errors"]):
      echo node & ": " & err.getStr()
  return 0

proc runEvalsTurnsCmd*(dotenvStart = "", argv: seq[string] = @[]): int =
  ## `waku evals turns [--window today|7d|all]`: the Your turns table,
  ## then every failing turn with the check that failed and its note.
  ## Offline: traces and ledger only, never a model call.
  discard loadDotenv(dotenvStart)
  var window = "7d"
  var i = 0
  while i < argv.len:
    if argv[i] == "--window":
      if i + 1 >= argv.len:
        echo "--window takes one of: " & observability.windows.join(", ")
        return 2
      window = argv[i + 1]
      inc i, 2
    else:
      inc i
  if window notin observability.windows:
    echo "--window takes one of: " & observability.windows.join(", ")
    return 2
  echo observability.turnsReport(loadSettings().home, window)
  return 0

proc writeUsage*() =
  ## What to run. Unknown commands land here with exit 1, like Python.
  echo "waku - local-first personal assistant (Nim port)"
  echo ""
  echo "Usage: waku <command>"
  echo ""
  echo "Commands:"
  for cmd in cliCommands:
    echo "  " & cmd

proc fetchHttp*(url: string): string =
  ## The real fetch for `skill install`: a GET with a 15s timeout
  ## (Python's `urlopen(raw, timeout=15)`). 4xx/5xx raises
  ## `HttpRequestError` carrying the status line, like urllib's
  ## HTTPError and `getContent` before it; the dispatch turns any
  ## fetch error into stderr + exit 1. The client comes from
  ## `http.nim`'s one helper, so a skill from an `https` URL gets the
  ## TLS context in a `-d:wakuTls` build and is refused before any
  ## byte goes out in the default one.
  ##
  ## NETBOUNDS (OCR follow-ups slice B/F2b): over `cappedFetchFollow`
  ## — the scheme is validated before the first dial AND before
  ## every redirect hop (a skill URL legitimately redirects: github
  ## raw/archive links 302, and Python followed them, so this seam
  ## follows too, max 5, each hop re-validated and body-capped;
  ## a hop to `gopher://` is refused here instead of dialed as
  ## plain HTTP as the stdlib client's following used to). No
  ## credentials ride this fetch, so no single-hop restriction;
  ## the client closes in `cappedFetch`'s bare finally per hop.
  let r = cappedFetchFollow(url, "GET", "", newHttpHeaders(),
    timeoutMs = 15000, maxRedirects = 5)
  if r.status in 400 .. 599:
    raise newException(HttpRequestError, r.statusLine)
  if r.truncated:
    raise newException(ValueError,
      "response body exceeds the " & $httpBodyCap & " byte cap")
  result = r.text

proc runSkillInstall*(url: string): int =
  ## `skill install <url>`: fetch, validate, drop into WAKU_HOME/skills.
  ## Port of the `skill install` dispatch in `waku/__main__.py`; errors
  ## print to stderr and exit 1 (Python's SystemExit prints to stderr
  ## with exit 1; real fetch failures there are tracebacks).
  try:
    echo installSkill(loadSettings().home, url, fetchHttp)
  except CatchableError as exc:
    stderr.writeLine(exc.msg)
    return 1
  return 0

proc runSkillExport*(argv: seq[string]): int =
  ## `skill export [flags]`: copy skills into another agent's skills
  ## folder. Base is the OS home, or this folder with `--project`
  ## (Python's `Path.home()`/`Path.cwd()`); lines print to stdout with
  ## exit 0, arg/file errors print to stderr with exit 1.
  try:
    let (targets, project, force) = parseExportArgs(argv)
    let lines = exportSkills(targets, loadSettings().home,
        if project: getCurrentDir() else: getHomeDir(), force)
    echo if lines.len > 0: lines.join("\n") else: "No skills found to export."
  except CatchableError as exc:
    stderr.writeLine(exc.msg)
    return 1
  return 0

proc runDashboard(dotenvStart: string, serve: bool): int =
  ## The `dashboard` command: build live deps, then validate-only
  ## (in-process callers) or serve the loop (the real binary). Missing
  ## registry fails like `connections` does — offline, before any socket.
  let dotenvPath = loadDotenv(dotenvStart)
  let registryPath = findProvidersToml()
  if registryPath.len == 0:
    stderr.writeLine "providers.toml not found from " & getCurrentDir() &
      " upward or beside the binary"
    return 1
  let rows = loadProviders(registryPath)
  # The Connections page is built from the other registry (T4c-2), so the
  # dashboard refuses for the same reason and in the same voice.
  if integrationRegistryError.len > 0:
    stderr.writeLine integrationRegistryError
    return 1
  if serve:
    let dp = if dotenvPath.len > 0: dotenvPath else: ".env"
    return serveDashboardCmd(rows, loadSettings(), dp)
  return checkDashboardCmd(rows, loadSettings(), dotenvPath)

proc runConnectCmd*(dotenvStart: string, argv: seq[string]): int =
  ## Port of `connect.cli_main`: `connect` names the two doors, an
  ## unknown name says what is available (exit 1), a known one runs its
  ## sign-in over the live adapters and prints its reply (exit 0 — even
  ## a refusal sentence, like Python). `home` comes from settings
  ## (`WAKU_HOME`), like every command here.
  discard loadDotenv(dotenvStart)
  let home = loadSettings().home
  let env = processEnv()
  let nowUnix = getTime().toUnix()
  let google = GoogleSeams(
    openBrowser: openBrowserLive,
    listenLoopback: listenGoogleLoopbackLive,
    exchange: exchangeGoogleLive,
    nowUnix: nowUnix)
  let livePost: HttpPostFn =
    proc(url, body, sessionId, bearer: string): HttpResult {.closure.} =
      liveHttpPost(url, body, sessionId, bearer)
  let liveFactory: StdioFactory =
    proc(spec: McpServerSpec): ExchangeFn {.closure.} =
      startStdioExchange(spec.command, spec.args, spec.env)
  let flow = oauthFlowWith(liveHttpPost, liveHttpGet, openBrowserLive,
    waitCallbackLive, liveRandInt)
  let signIn: MemorySignInFn =
    proc(home, name: string): tuple[ok: bool, msg: string,
        identity: string] {.closure.} =
      let (ok, msg) = mcpLogin(home, name, env, livePost, liveFactory,
        nowUnix, oauthFlow = flow)
      let identity =
        if ok: mcpIdentity(authFilePath(home, name), nowUnix)
        else: ""
      (ok, msg, identity)
  let (msg, code) = cliConnect(argv, home, google, signIn)
  echo msg
  return code

proc runMcpCmd*(argv: seq[string]): int =
  ## Port of `cli_main` in `mcp_cli.py`: `mcp` lists, `mcp login` forgets
  ## the token and reconnects, `mcp logout` forgets it. `home` comes from
  ## settings (`WAKU_HOME`), `env` from the process — the helpers take
  ## both by parameter, so tests pin them via `WAKU_HOME` + tmp homes.
  ## An `oauth` login refuses honestly naming 6c (no browser flow yet).
  let env = processEnv()
  let home = loadSettings().home
  let nowUnix = getTime().toUnix()
  if argv.len == 0:
    try:
      for line in mcpListLines(home, nowUnix):
        echo line
      return 0
    except ValueError as exc:
      stderr.writeLine(exc.msg)
      return 1
  if argv.len == 2 and argv[0] == "logout":
    let (msg, code) = mcpLogout(home, argv[1])
    echo msg
    return code
  if argv.len == 2 and argv[0] == "login":
    try:
      let livePost: HttpPostFn =
        proc(url, body, sessionId, bearer: string): HttpResult {.closure.} =
          liveHttpPost(url, body, sessionId, bearer)
      let liveFactory: StdioFactory =
        proc(spec: McpServerSpec): ExchangeFn {.closure.} =
          startStdioExchange(spec.command, spec.args, spec.env)
      let (ok, msg) = mcpLogin(home, argv[1], env, livePost,
        liveFactory, nowUnix, oauthFlow = oauthFlowWith(liveHttpPost,
          liveHttpGet, openBrowserLive, waitCallbackLive, liveRandInt))
      echo msg
      return if ok: 0 else: 1
    except ValueError as exc:
      stderr.writeLine(exc.msg)
      return 1
  echo "Usage: waku mcp / waku mcp login <name> / waku mcp logout <name>"
  return 1

# ── the gateway commands (7d2) ──────────────────────────────────────
#
# Python reaches these four through the `__main__.py` dispatch, and each
# of them reads its credentials from a process that already ran
# `_load_env()` at import time. The port has no import-time side effect,
# so every command here loads the `.env` itself before it reads a single
# var — and `dotenvStart` is how a test points that walk at a temp dir
# instead of the checkout's `.env`.

type
  GatewayAgent* = ref object
    ## One live agent behind a gateway command: Python's
    ## `GatewayAgentRunner(_build_agent, session_id="telegram")` pair.
    ## A `ref` because the `RespondFn` has to mutate the SAME agent on
    ## every turn (session history, tracer, ledger) — the dashboard's
    ## `WakuBox` is the same shape for the same reason.
    waku*: Waku
    source*: string

proc newGatewayAgent*(source: string, w: Waku): GatewayAgent =
  ## The agent one gateway command owns.
  GatewayAgent(waku: w, source: source)

proc gatewayRespond*(agent: GatewayAgent): RespondFn =
  ## One agent turn for a gateway: the real `Waku.respond`, tagged with
  ## the gateway the message arrived through (`source`, so the unified
  ## chat can show its origin) and mirrored to the terminal by the same
  ## `_observer` every Python gateway runner passes. The runner wraps this
  ## in `accountedRespond`, so a failed turn still lands on the handle's
  ## status.
  result = proc(text: string): string {.closure.} =
    agent.waku.respond(text, observer = liveObserver,
      source = agent.source).reply

proc buildGatewayAgent*(source, dotenvStart, homeEnv: string): (bool,
    GatewayAgent, string) =
  ## The agent behind one gateway command: the CLI app (settings →
  ## registry → client → db) on a session thread of its own, and the
  ## failure as a line instead of an exception — `chat` and `brief`
  ## print it and exit 1, and a gateway command does the same.
  try:
    var w = buildCliApp(dotenvStart, homeEnv)
    w.session.sessionId = source  # its own conversation thread
    return (true, newGatewayAgent(source, w), "")
  except ClientConfigError as exc:
    return (false, nil, exc.msg)

proc gatewayLog(logger: LogFn): LogFn =
  ## The terminal mirror for a gateway command: the injected one, else
  ## plain stdout — the same default `voiceMain` uses, and the same
  ## place Python's `print()` puts the banner and the posture.
  ## Divergence: a refusal (a missing credential, a missing engine)
  ## travels the same mirror, where Python's `SystemExit` would go to
  ## stderr; one stream per command keeps a person's terminal honest
  ## about what the command did.
  if logger.isNil:
    result = proc(line: string) = echo line
  else:
    result = logger

proc runTelegramCmd*(dotenvStart = "", logger: LogFn = nil): int =
  ## `waku telegram`: the live long-poll (port of `telegram.py::main`).
  ## The token check, then the runner's agent, then the blocking loop
  ## (`telegramRun` prints the banner and the posture itself, exactly
  ## where Python prints both). Returns 0 when the loop ends.
  let log = gatewayLog(logger)
  discard loadDotenv(dotenvStart)
  let token = getEnv("TELEGRAM_BOT_TOKEN")
  if token.len == 0:
    log(telegramMissingTokenLine)
    return 1
  let (ok, agent, why) = buildGatewayAgent("telegram", dotenvStart, "")
  if not ok:
    log(why)
    return 1
  telegramRun(newTelegramLive("telegram"), liveTelegramHttp,
    parseAllowedIds(getEnv("TELEGRAM_ALLOWED_USER")), token,
    gatewayRespond(agent), log, processEnv())
  return 0

proc runDiscordCmd*(dotenvStart = "", logger: LogFn = nil): int =
  ## `waku discord`: the gateway command (port of `discord.py::main`).
  ## Same order as Python: `.env`, token check, then `client.run(token)`.
  ## `discordServe` owns the dial and the reconnect, and it is where this
  ## port says honestly that the encrypted dial is missing (see
  ## `liveDiscordWire`); `DISCORD_HOME` gives the bot its own memory home.
  ## Returns 0 when the loop ran, 1 when it refused.
  let log = gatewayLog(logger)
  discard loadDotenv(dotenvStart)
  let token = getEnv("DISCORD_BOT_TOKEN")
  if token.len == 0:
    log(discordMissingTokenLine)
    return 1
  let (ok, agent, why) = buildGatewayAgent("discord", dotenvStart,
    "DISCORD_HOME")
  if not ok:
    log(why)
    return 1
  return discordServe(newDiscordLive("discord"), token, gatewayRespond(agent),
    log, processEnv())

proc runWhatsappCmd*(dotenvStart = "", logger: LogFn = nil): int =
  ## `waku whatsapp`: the webhook server (port of `whatsapp.py::main`).
  ## The four credentials are checked in Python's order, each with its own
  ## line, then the live server binds `0.0.0.0:5000` and blocks in
  ## `accept`: `take = nil` is the standalone command (a `TakeConn` is
  ## the dashboard's multiplexed loop, 7d2-3), which is why a stop here
  ## needs a second Ctrl-C — documented on `serveWhatsapp`. Returns 0
  ## when the server stops.
  let log = gatewayLog(logger)
  discard loadDotenv(dotenvStart)
  for field in whatsappSetupLines:
    if getEnv(field.name).len == 0:
      log(field.line)
      return 1
  let (ok, agent, why) = buildGatewayAgent("whatsapp", dotenvStart, "")
  if not ok:
    log(why)
    return 1
  serveWhatsapp(newWhatsappLive("whatsapp"), getEnv("WHATSAPP_VERIFY_TOKEN"),
    getEnv("WHATSAPP_APP_SECRET"), getEnv("WHATSAPP_ALLOWED_PHONE"),
    getEnv("WHATSAPP_TOKEN"), getEnv("WHATSAPP_PHONE_NUMBER_ID"),
    liveWhatsappPost, gatewayRespond(agent), log)
  return 0

proc runVoiceCmd*(dotenvStart = "", logger: LogFn = nil): int =
  ## `waku voice`: the live voice session (port of `voice.py::main`).
  ## No supervisor and no gateway handle: voice is a foreground command
  ## in Python too (there is no voice row in the integrations registry),
  ## so this is `voiceMain` over the real agent, the real recorder
  ## starter behind `WAKU_MIC_COMMAND` and Ctrl-C wired to both loops.
  ## Returns what `voiceMain` returns: 0 for a session that ended, 1 for
  ## an honest refusal (a missing engine, a mic that would not open).
  let log = gatewayLog(logger)
  discard loadDotenv(dotenvStart)
  let (ok, agent, why) = buildGatewayAgent("voice", dotenvStart, "")
  if not ok:
    log(why)
    return 1
  let env = processEnv()
  let openMic: MicOpenFn =
    proc(): ExternalMic {.closure.} =
      externalMic(startRecorderLive, env.getOrDefault("WAKU_MIC_COMMAND", ""))
  return voiceMain(env, gatewayRespond(agent), openMic, logger = log,
    stop = installVoiceInterrupt())

proc workerChildLines*(agent, stdinLine: string,
    gather: GatherFn, brief: BriefFn = nil): seq[JsonNode] =
  ## Pure worker entrypoint: one stdin line in, the child lines out.
  ## An agent with no worker, an unreadable line and a structurally
  ## invalid task each answer ONE valid `error` line, and `gather` is
  ## never called for them. An error line carries no reply, so the
  ## parent fails open to its own loop — which is the answer a broken
  ## worker should cost, never a turn that reads as success or a broken
  ## pipe that reads as nothing at all.
  ##
  ## T2: the dispatch lives in `workers.nim` now; this keeps its shape
  ## so existing callers bind one table with `gather` as its entry.
  ## T3: `brief` rides the same table when it is bound; nil keeps the
  ## gather-only wire for callers that bind no briefing.
  runWorkerLines(agent, stdinLine, workerTable(gather, brief))

proc readTaskLine(): string =
  ## Exactly one line, per the contract: a worker that kept reading
  ## could hang on a parent that already went away.
  try:
    result = stdin.readLine()
  except EOFError, IOError:
    result = ""

proc graphBuilderPrompt(task: JsonNode): string =
  ## The one drafting prompt: the fixed skill-graph schema plus the
  ## parcel the parent curated. The child never searches: goal,
  ## targets and context are the whole brief.
  result = skillGraphDraftPrompt()
  result.add("\n\nParent-curated parcel (use only this; do not search):\n")
  result.add("goal:\n" & pretty(taskGoal(task)) & "\n")
  result.add("targets:\n" & pretty(taskTargets(task)) & "\n")
  let curated = taskGraphBuilderContextCurated(task)
  let memText = curated.jget("mem_text").getStr()
  if memText.strip().len > 0:
    result.add("memory:\n" & memText & "\n")
  let skillMd = curated.jget("skill_md").getStr()
  if skillMd.strip().len > 0:
    result.add("reference skill:\n" & skillMd & "\n")
  let cards = curated.jget("cards")
  if cards.kind == JArray and cards.len > 0:
    result.add("cards:\n" & pretty(cards) & "\n")

proc graphBuilderGenerate(w: Waku, task: JsonNode, model: string): JsonNode =
  ## One read-only graph draft: the model authors the manifest and the
  ## response usage rides back so the worker can report the spend.
  ## Nothing here validates, writes or compiles; the validator closure
  ## is the only reader of the draft. An answer that is not JSON still
  ## travels back as `{}` and a non-empty reply, so the validator's
  ## report carries the failure instead of a silent no-op.
  let resp = w.client.create(%*{"model": model,
    "max_tokens": w.settings.maxTokens,
    "messages": @[%*{"role": "user",
      "content": graphBuilderPrompt(task)}]})
  let text = textOf(resp.jget("content")).strip()
  let usage = resp.jget("usage")
  result = %*{"reply": "", "graph_json": %*{},
    "usage": {"kind": "skill_graph", "model": model,
              "in": usageNum(usage, "in"),
              "out": usageNum(usage, "out")}}
  if text.len == 0:
    return
  try:
    result["graph_json"] = parseJson(text)
  except JsonParsingError as exc:
    let why = "graph draft is not JSON: " & exc.msg
    result["reply"] = %why
    result["logs"] = %*[{"level": "error", "message": why}]
    return
  let name = result["graph_json"].jget("name").getStr()
  result["reply"] = %(if name.len > 0: "draft graph for " & name & " ready"
                     else: "draft graph ready")

proc graphBuilderValidate(graph: JsonNode): JsonNode =
  ## The read-only half of `buildWorkerApp` for this role: the
  ## validator's schema and the skill generator's fixed template, both
  ## in memory. No file is written, no compiler runs, no `.so` exists
  ## after this call, so `no_compile` has nothing to gate here.
  try:
    let parsed = validateSkillGraph(graph)
    let source = generateSkillNim(parsed)
    %*{"ok": true, "errors": [], "skillgen_bytes": source.len}
  except CatchableError as exc:
    %*{"ok": false, "errors": [exc.msg]}

proc serveGraphBuilderA2a*(w: Waku, expectedAgent: string): tuple[bound, terminal: bool] =
  ## T6: the phase-2 HTTP surface for the graph-builder clone. The
  ## parent reserved the loopback port and minted the one-shot token;
  ## this binds them, serves the card and one token-guarded JSON-RPC
  ## endpoint, and streams the turn as SSE. A bind failure answers
  ## `bound: false` so the caller keeps the phase-1 stdio path.
  ## When `WAKU_A2A_SOCK` names a socket path the same surface binds
  ## that AF_UNIX path instead of the loopback port; the token gate
  ## is common to both transports and a Unix bind failure answers
  ## `bound: false` exactly like a TCP one.
  ##
  ## T7: `expectedAgent` is the `--agent` this binary was spawned with.
  ## A parcel for another slug is refused before any model call, so a
  ## swapped parcel never drafts.
  var port = 0
  try:
    port = parseInt(getEnv(a2aPortEnv))
  except ValueError:
    port = 0
  let token = getEnv(a2aTokenEnv)
  let sockPath = getEnv(a2aSockEnv)
  if token.len == 0 or (sockPath.len == 0 and port <= 0):
    return (bound: false, terminal: false)
  var deadlineMs = a2aDefaultDeadlineMs
  try:
    let asked = parseInt(getEnv(a2aDeadlineEnv))
    if asked >= 1000:
      deadlineMs = asked
  except ValueError:
    discard
  let card = graphBuilderCard(if sockPath.len > 0: "unix://" & sockPath
                              else: "http://127.0.0.1:" & $port)
  let turn: A2aTurnFn = proc(task: JsonNode,
      emit: A2aEmit): JsonNode {.closure.} =
    ## One A2A turn is the same worker turn: the request's parcel is the
    ## stdin line, and every child line is one SSE frame. The seams are
    ## rebuilt per request because the parcel carries the model override.
    ## T7: a parcel whose slug is not this spawn's agent is refused
    ## before any model call.
    if graphBuilderAgentName(task) != expectedAgent:
      let turnId = task.jget("turn_id").getStr()
      let traceId = task.jget("trace_id").getStr()
      let errLine = makeChildLine("error", traceId, turnId,
        expectedAgent, 0, %*{"message": "graph-builder parcel slug '" &
          taskGoal(task).jget("slug").getStr().strip() &
          "' does not match agent '" & expectedAgent & "'"})
      emit("error", errLine)
      return a2aTaskFromLines(turnId, @[errLine])
    let graphModel = taskGraphBuilderModel(task)
    let overrideModel = if graphModel.len > 0: graphModel
                        else: w.settings.model
    let generate: GenerateFn = proc(t: JsonNode): JsonNode {.closure.} =
      graphBuilderGenerate(w, t, overrideModel)
    let validate: ValidateFn = proc(g: JsonNode): JsonNode {.closure.} =
      graphBuilderValidate(g)
    let lines = runGraphBuilderWorker(task, validate, generate)
    for line in lines:
      emit(line.jget("type").getStr(), line)
    a2aTaskFromLines(task.jget("turn_id").getStr(), lines)
  if sockPath.len > 0:
    serveA2aUnix(sockPath, token, card, turn, deadlineMs)
  else:
    serveA2a(port, token, card, turn, deadlineMs)

proc gatherWorkerState*(w: var Waku, model, memoryText: string): JsonNode =
  ## One gather worker turn as state (T3): `runGather` under a
  ## collecting observer, so the engine's `node_end` steps land in
  ## `state["steps"]` sanitized {node, ms, error} and any `tool`
  ## passthrough a node ever emits lands likewise in
  ## `state["tool_events"]`. The pure half (`runGatherWorker`) turns
  ## both into child lines; keys with nothing recorded stay absent,
  ## so a gather that recorded neither reads exactly as before.
  var steps: seq[JsonNode] = @[]
  var toolEvents: seq[JsonNode] = @[]
  proc collect(kind: string, ev: JsonNode) {.closure.} =
    if kind == "node_end":
      steps.add(sanitizeNodeStep(ev))
    elif kind == "tool":
      toolEvents.add(sanitizeToolEvent(ev))
  result = runGather(w, collect, writeDraft = false, model = model,
    memoryText = memoryText)
  if steps.len > 0:
    result["steps"] = %steps
  if toolEvents.len > 0:
    result["tool_events"] = %toolEvents

proc briefWorkerState*(w: var Waku, model, memoryText: string,
    searchFetch: SearchFetchFn = liveSearchFetch,
    gmailFetch: GmailHttpFn = liveGmailFetch,
    gmailNow: GmailClockFn = liveGmailNow,
    mcpTools: seq[Tool] = @[],
    googleFetch: GoogleHttpFn = liveGoogleFetch,
    googleNow: GoogleClockFn = nil,
    ghEnabled: bool = false,
    ghRun: GhRunner = liveGhRun,
    ghRepo: string = "",
    gitlabGet: GitlabGetFn = liveGitlabGet,
    browseFetch: BrowseFetchFn = liveBrowseFetch): JsonNode =
  ## One brief worker turn as state (T3): the loop run of
  ## `runBriefHeadless` (`brief.nim`) under a collecting observer, so
  ## the loop's own llm usage sums into `state["usage"]` — only when
  ## at least one llm call reported usage, the no-invented-charge
  ## rule — and its tool calls land sanitized in
  ## `state["tool_events"]`. The observer drops every `llm` event
  ## itself: the summed cost line is the one booking, and forwarding
  ## the events would double-count it in the parent.
  ##
  ## This mirrors `runBriefHeadless`'s setup (model override, memory
  ## snapshot) with the observer added; keep the two in step. The CLI
  ## brief files its reply to the outbox, this one books its spend.
  ##
  ## B5+B6: when `respond` raises before any llm usage or tool event
  ## was recorded, sleep one second and retry respond ONCE (a second
  ## failure propagates the same way, with whatever it accumulated);
  ## when it raises after recording some, raise `BriefFailed`
  ## carrying the partial usage (only when sawLlm) and tool events
  ## so the runner books them ahead of the error line. No retry
  ## anywhere else; llm events are still never forwarded.
  ##
  ## worker-live-tools T3: the worker binds the read-only subset
  ## (`buildWorkerTools`, gmail gated on this app's `settings.gmail`)
  ## as its tools before responding — here only: `buildWorkerApp`
  ## still builds no registry, the gather path is untouched (the
  ## plugin path binds the same subset in its own worker scope),
  ## and the CLI brief keeps the full registry via `buildCliApp`.
  ## The subset holds no db or store tool, so the single-writer rule
  ## holds; a gmail token refresh may rewrite the worker home's
  ## token file, the risk the user accepted in Log L5.
  ##
  ## S16: `self_inventory` binds from this app's loaded settings and
  ## the live bundled dirs. S19: `mcpTools` rides the same binding —
  ## presence for the inventory plus, by exact name, the callable
  ## filtered `engram_mem_search` when the caller supplies it (the
  ## subprocess entrypoint spawns that one filtered, scrubbed-env
  ## connection; tests pass `@[]`). The brain line answers from
  ## that supplied list, never a fabricated one.
  if model.len > 0:
    w.settings.model = model
  if memoryText.strip().len > 0:
    let snapshot = memoryText
    w.session.retrieve = proc(msg: string, notify: Observer): string =
      snapshot
  w.tools = buildWorkerTools(w.settings.home, w.settings.gmail,
    searchFetch, gmailFetch, gmailNow, settings = w.settings,
    mcpTools = mcpTools, bundled = bundledSkillDirs(),
    googleFetch = googleFetch, googleNow = googleNow,
    ghEnabled = ghEnabled, ghRun = ghRun, ghRepo = ghRepo,
    gitlabGet = gitlabGet, browseFetch = browseFetch)
  var totalIn, totalOut = 0
  var sawLlm = false
  var toolEvents: seq[JsonNode] = @[]
  proc collect(kind: string, ev: JsonNode) {.closure.} =
    if kind == "llm":
      let u = ev.jget("usage")
      if u.kind == JObject:
        totalIn += u.jget("in").getInt(0)
        totalOut += u.jget("out").getInt(0)
      sawLlm = true
    elif kind == "tool":
      toolEvents.add(sanitizeToolEvent(ev))
  let briefModel = w.settings.model
  proc failBrief(exc: ref CatchableError) {.closure.} =
    ## B6: a run that raised after recording usage or tool calls
    ## keeps its partials on the `BriefFailed` channel (usage only
    ## when an llm call reported counts), msg preserved — the
    ## runner books tool line, cost line, then the error line.
    var bf = newException(BriefFailed, exc.msg)
    if sawLlm:
      bf.usage = %*{"kind": "brief", "model": briefModel,
        "in": totalIn, "out": totalOut}
    if toolEvents.len > 0:
      bf.toolEvents = %toolEvents
    raise bf
  var reply: string
  var retryErr: ref CatchableError = nil
  try:
    reply = w.respond(briefPrompt, collect, source = "brief").reply
  except CatchableError as exc:
    if sawLlm or toolEvents.len > 0:
      failBrief(exc)
    # B5: nothing was spent or recorded, so the failure bought no
    # work — one transient upstream error must not kill the worker.
    # Sleep a second and respond once more; a second failure takes
    # this same path with whatever the second attempt accumulated.
    # The second failure is captured, not re-raised in place: raising
    # it inside this handler self-loops its `.up` chain in the RTL
    # (respond bare-raises the provider error, this raise pushes it
    # again), and unwinding then spins forever looking for `exc`.
    sleep(1000)
    try:
      reply = w.respond(briefPrompt, collect, source = "brief").reply
    except CatchableError as exc2:
      if sawLlm or toolEvents.len > 0:
        failBrief(exc2)
      retryErr = exc2
  if retryErr != nil:
    raise retryErr
  result = %*{"reply": reply, "draft_path": ""}
  if sawLlm:
    result["usage"] = %*{"kind": "brief", "model": w.settings.model,
      "in": totalIn, "out": totalOut}
  if toolEvents.len > 0:
    result["tool_events"] = %toolEvents

proc runWorkerCmd*(args: seq[string], dotenvStart = ""): int =
  ## `waku --role worker --agent <name>`: the child half of the
  ## delegation contract. Exit 0 whenever a valid child line reached
  ## stdout — unknown agent and invalid task included, because an
  ## `error` line is an answer the parent can parse (it fails open on
  ## the empty reply) — and 1 only when no line could exist at all.
  ##
  ## The worker builds `buildWorkerApp`, not the full CLI app, and runs
  ## `runGather` with `writeDraft = false`: no `state.db`, no tools, no
  ## plugins, no outbox copy, and a silent tracer. The orchestrator owns
  ## every runtime write of the turn (design doc, trace rule).
  ##
  ## T19: the task line may also name the model this worker must run on.
  ## The override is read after the app exists (a broken config still
  ## fails fast, without waiting on the parent's line) and handed to
  ## `runGather`, the one call it governs. Empty means inherit: the
  ## worker runs on the parent's model, exactly as before.
  ##
  ## T21-D: the task line may also carry a read-only memory snapshot in
  ## `context`. It is read after the app exists and handed to `runGather`
  ## as `memoryText`, so the worker uses it as its memory scan without
  ## opening a store. Empty keeps today's unavailable text.
  ##
  ## T3: `brief` runs headless beside `gather`: `briefWorkerState`
  ## answers through the loop (the `runBriefHeadless` setup plus a
  ## collecting observer, so its spend books a cost line) without
  ## filing the outbox, on the same model override and memory
  ## snapshot. Both closures stay lazy — only the dispatched agent
  ## runs.
  ##
  ## T2 graph-builder: `--agent graph-builder:<slug>` reads the `v=2`
  ## parcel and drafts one graph from `goal`, `targets` and
  ## `context_curated` over the worker's own client. `capabilities`
  ## and `no_compile` name what the parent allows; this role can only
  ## read, so the validator and the skill generator run dry (in memory)
  ## and it never writes or compiles. No `state.db`, tools, plugins,
  ## memory store or outbox, and the orchestrator stays the single
  ## writer of the turn (T3 gates the compile in the parent).
  let role = workerRole(args)
  if not role.isWorker:
    writeUsage()
    return 1
  let isGraphBuilder = role.agent.startsWith(graphBuilderPrefix) and
    role.agent.len > graphBuilderPrefix.len
  var gather: GatherFn = nil
  var brief: BriefFn = nil
  var pluginRun: PluginFn = nil
  var taskLine = ""
  if role.agent in delegateWorkers or isPluginAgent(role.agent) or
      isGraphBuilder:
    var w: Waku
    try:
      w = buildWorkerApp(dotenvStart)
    except ClientConfigError as exc:
      # No worker app at all: stderr and exit 1, which the parent reads
      # as a failed worker and fails open.
      stderr.writeLine(exc.msg)
      return 1
    if isGraphBuilder and a2aHttpOn(getEnv(a2aHttpEnv)):
      # T6: the parent drives this turn over loopback HTTP; a bind
      # failure falls through to the stdio line the parent also wrote.
      let served = serveGraphBuilderA2a(w, role.agent)
      if served.bound:
        return 0
    taskLine = readTaskLine()
    let model = taskLineModel(taskLine)
    let memoryText = taskLineContext(taskLine)
    gather = proc(): JsonNode = gatherWorkerState(w, model, memoryText)
    brief = proc(): JsonNode = briefWorkerState(w, model, memoryText,
      mcpTools = engramSearchTools(w.settings.home),
      ghEnabled = w.settings.ghTool, ghRepo = w.settings.ghRepo)
    if isPluginAgent(role.agent):
      # The tested unit owns the whole handoff (parse, wire field,
      # headless run): this stays a one-line bind like gather/brief.
      let overrideModel = if model.len > 0: model
                          else: w.settings.model
      # S16: the same loaded settings and bundled dirs reach the
      # plugin worker's self_inventory binding. S19: mcpTools is
      # this subprocess's one filtered spawn — `engramSearchTools`
      # connects only the stdio `engram` spec with a scrubbed env
      # and keeps only `mem_search`, once per worker run; presence
      # for the inventory and the callable search tool ride the
      # same list (see briefWorkerState).
      pluginRun = pluginTaskRunner(w.settings.home,
        role.agent[pluginGraphPrefix.len .. ^1], taskLine,
        overrideModel, memoryText, w.client, w.settings.gmail,
        settings = w.settings,
        mcpTools = engramSearchTools(w.settings.home),
        bundled = bundledSkillDirs(),
        ghEnabled = w.settings.ghTool, ghRepo = w.settings.ghRepo)
    if isGraphBuilder:
      # The same-binary graph-builder: one model draft, then the
      # dry-run validator/generator over it. Both closures stay here so
      # the pure module keeps its offline tests.
      # T7: refuse a parcel for another slug before any model call.
      var parcelAgent = ""
      var parcelTurn = ""
      var parcelTrace = ""
      try:
        let parsed = parseJson(taskLine.strip())
        parcelAgent = graphBuilderAgentName(parsed)
        parcelTurn = parsed.jget("turn_id").getStr()
        parcelTrace = parsed.jget("trace_id").getStr()
      except CatchableError:
        discard
      if parcelAgent.len > 0 and parcelAgent != role.agent:
        stdout.writeLine($makeChildLine("error", parcelTrace, parcelTurn,
          role.agent, 0, %*{"message": "graph-builder parcel slug '" &
            parcelAgent & "' does not match agent '" & role.agent & "'"}))
        return 0
      let graphModel = taskGraphBuilderModel(taskLine)
      let overrideModel = if graphModel.len > 0: graphModel
                          else: w.settings.model
      let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
        graphBuilderGenerate(w, task, overrideModel)
      let validate: ValidateFn = proc(graph: JsonNode): JsonNode {.closure.} =
        graphBuilderValidate(graph)
      let body: WorkerBody = proc(task: JsonNode): seq[JsonNode] {.closure.} =
        runGraphBuilderWorker(task, validate, generate)
      for child in runWorkerLines(role.agent, taskLine,
          @[(agent: role.agent, body: body)]):
        stdout.writeLine($child)
      return 0
  # An unknown agent answers here, without an app and without reading
  # stdin: there is nothing to run, so there is nothing to wait for.
  # A plugin agent runs through its own table entry, built per turn
  # because plugin names are dynamic — unlike the static gather/brief
  # entries `workerChildLines` binds.
  if isPluginAgent(role.agent):
    for child in runWorkerLines(role.agent, taskLine,
        @[(agent: role.agent,
            body: pluginBody(role.agent, pluginRun))]):
      stdout.writeLine($child)
    return 0
  for child in workerChildLines(role.agent, taskLine, gather, brief):
    stdout.writeLine($child)
  return 0

proc runCommand*(args: seq[string], dotenvStart = "",
                 serve = false): int =
  ## Dispatch one command line. `dotenvStart` pins the `.env` search for
  ## tests (default: the working directory, like a real run). `serve`
  ## is true only when this call owns the process (the real binary): the
  ## dashboard then serves its loop, otherwise it validates-only so
  ## in-process callers (tests, embedding) never block on a socket. The
  ## four gateway commands forward `dotenvStart` for the same reason: a
  ## gateway dispatch reads the `.env` before its credentials, so a test
  ## points it at a temp dir to keep the checkout's `.env` out.
  ##
  ## `--role` is checked before every command, so a worker can never
  ## fall through into `chat` and open a REPL in the parent's terminal.
  ## `--role orchestrator` is the default process (design Lot-1 takes no
  ## role flag): accepted and stripped, then dispatch continues as without
  ## it. Any other non-worker `--role` is usage + exit 1.
  if args.len > 0 and args[0] == "--role":
    if args.len >= 2 and args[1] == "orchestrator":
      if args.len == 2:
        return runCommand(@[], dotenvStart, serve)
      return runCommand(args[2 .. ^1], dotenvStart, serve)
    return runWorkerCmd(args, dotenvStart)
  if args.len == 0 or args[0] == "chat":
    return runChat(dotenvStart)
  if args[0] == "dashboard":
    return runDashboard(dotenvStart, serve)
  if args[0] == "--help":
    writeHelp()
    return 0
  if args[0] == "--version":
    writeVersion()
    return 0
  if args[0] == "connections":
    return runConnections()
  if args[0] == "brief":
    return runBriefCmd(dotenvStart)
  if args[0] == "gather":
    return runGatherCmd(dotenvStart)
  if args[0] == "evals" and args.len >= 2 and args[1] == "turns":
    return runEvalsTurnsCmd(dotenvStart, args[2 .. ^1])
  if args[0] == "evals":
    writeUsage()
    return 1
  if args[0] == "skill" and args.len >= 2 and args[1] == "export":
    return runSkillExport(args[2 .. ^1])
  if args[0] == "skill" and args.len >= 3 and args[1] == "install":
    return runSkillInstall(args[2])
  if args[0] == "skill":  # known subcommand, wrong shape: usage + exit 1, like Python
    writeUsage()
    return 1
  if args[0] == "mcp":  # phase 6b: real list/login/logout (oauth login names 6c)
    return runMcpCmd(if args.len > 1: args[1 .. ^1] else: @[])
  if args[0] == "connect":
    return runConnectCmd(dotenvStart,
      if args.len > 1: args[1 .. ^1] else: @[])
  if args[0] == "telegram":  # phase 7d2: the live long-poll
    return runTelegramCmd(dotenvStart)
  if args[0] == "discord":  # phase 7d2: the gateway loop (dial in discordServe)
    return runDiscordCmd(dotenvStart)
  if args[0] == "whatsapp":  # phase 7d2: the live webhook server
    return runWhatsappCmd(dotenvStart)
  if args[0] == "voice":  # phase 7d2: the live voice session
    return runVoiceCmd(dotenvStart)
  if args[0] == "capability-request":
    let subArgs = if args.len > 1: args[1 .. ^1] else: @[]
    if subArgs.len > 0 and subArgs[0] in
        ["check", "publish", "reconcile", "resolve"]:
      discard loadDotenv(dotenvStart)
      var settings = loadSettings()
      var seams = CapabilityRequestSeams(
        ghEnabled: settings.ghTool,
        model: settings.model)
      if subArgs[0] == "check":
        seams.ghRun = (proc(argv: seq[string]): tuple[ok: bool,
            text: string] {.closure.} = liveGhRun(argv))
        if settings.ghTool:
          try:
            let setup = loadCliSetup(dotenvStart)
            settings = setup.settings
            seams.ghEnabled = setup.settings.ghTool
            seams.model = setup.settings.model
            seams.client = setup.client
          except CatchableError as exc:
            seams.clientError = exc.msg
      return runCapabilityRequestCmd(settings.home, subArgs, seams)
    return runCapabilityRequestCmd(loadSettings().home, subArgs)
  writeUsage()  # unknown, like Python: usage + exit 1
  return 1

when isMainModule:
  quit(runCommand(commandLineParams(), serve = true))
