## Dashboard backend — units 8a (GET reads) + 8b (POST mutations, SSE,
## reveal, server loop) of the Nim port.
##
## Port target: `waku/ops/dashboard.py` `Handler.do_GET` (8a: `/api/data`
## as a bounded status document, NOT the full `collect()` blob,
## `/api/models`, `/api/events`, statics + index fallback) plus the 8b
## slice of `Handler.do_POST`: `/api/chat`, `/api/memory`, `/api/settings`,
## `/api/query`, `/api/session`, `/api/pin`, `/api/connections`,
## `/api/connections/test`, `/api/providers`, `/api/reveal` (a GET in
## Python — a side effect, so it landed here rather than in 8a) and
## `/api/voice`, the SSE streams (`/api/chat/stream`, `/api/graph/stream`)
## and the server loop (port walk, gateway lifecycle, accept loop).
##
## Unit 8c owns the compare arena through `arena.nim` (the store, the
## reprice-at-read scoreboard, the race/judge seams): GET
## `/api/compare/history` plus POST `clear` / `regrade` / `delete_run` /
## `compare/stream`. Unit 8d owns the memory + judgment arenas through
## `memory_arena.nim` (the scorer, the fixture discovery, the hosted
## seams, the judgment board): GET `/api/judgment-arena`,
## `/api/memory-arena`, `/api/memory-arena/stores` plus POST
## `/api/judgment-arena/key`, `/api/memory-arena/clean` and both arena
## streams. Unknown API paths 404; nothing renders the SPA shell as data.
##
## Like 8a, every handler stays pure dispatch over injected deps: the
## agent turn, the graph runner, the transcriber, the editor open, the
## connection probes and the socket loop all arrive as seams (the 5d2
## pattern — no process-global mutable state, so tests stay 100% offline
## with stub fns like phase 3e's stub `FetchFn`).
##
## Two divergences from Python, both documented in the phase task file:
##
## - `/api/data` is a STATUS SUBSET (generated_at, home, provider, model,
##   usage, trace pointer), not `collect()`. The full blob
##   (turns from traces, db introspection, skills, graph topologies, eval
##   report) is most of dashboard.py and lands across the remaining 8x
##   units; the route contract pins PATHS, not payload keys, so the
##   subset keeps `test_route_contract.py` green. `connections` is NOT
##   part of the subset: it carries the full card views (`group`, `fields`
##   included), exactly like Python's `collect()`, because the Connections
##   tab groups by them.
## - Response bodies render with stdlib `$` (compact JSON) instead of
##   Python's `json.dumps` spaced separators. Files the dashboard READS
##   (usage.jsonl, chat meta) keep `jsonDumps` parity; HTTP bodies are
##   parsed by the browser, so byte shape is not a contract.
## - `bindHost` does not print the off-loopback warning (a side effect);
##   the caller prints it. `dashboardPort` falls back to 7777 on a
##   non-numeric env value where Python would raise — startup must not
##   crash on a typo.
## - `/` and `/static/...` answer from the compile-time embed of
##   `data/static/` when `DashboardDeps.staticDir` is `""`, which is
##   what `findStaticDir` returns for a binary with no checkout beside it.
##   A configured `staticDir` still wins and still reads the disk, so
##   frontend edits in a checkout need no rebuild and the Python
##   behaviour is unchanged there. The embed is what makes the shipped
##   binary a single file (see the embed section below).

import std/httpclient
import std/json
import std/math
import std/monotimes
import std/nativesockets
import std/net
import std/os
import std/strutils
import std/syncio
import std/tables
import std/times

import db_connector/db_sqlite

import ./app
import ./apple
import ./arena
import ./arena_live
import ./catalog
import ./cli
import ./client
import ./commands
import ./aggregate
import ./connect
import ./config
import ./db
import ./delegate
import ./workers
import ./discord
import ./experimental
import ./gather
import ./gateway
import ./github
import ./gitlab
import ./http
import ./integrations
import ./observe
import ./mcp
import ./judgment_cases
import ./memory_arena
import ./memory_live
import ./providers
import ./registry
from ./graph/registry import enabledWorkflows, defaultPlugins, parsePluginList,
  pluginGraph, pluginGraphNames, registerPluginGraph, workflowNames
from ./graph/inventory import inventoryEntries, SkillStatus
import ./graph/hostfns
import ./graph/plugins
from ./graph/engine import runGraph, describe
import ./schedule
import ./search
import ./rungraph
import ./session
import ./supervisor
import ./skills except FetchFn
import ./telegram
import ./tools
from ./trace import compose, tracerEvent
import ./triage
import ./voiceio
import ./whatsapp
import ./wire
import ./dashboard/deps
import ./dashboard/static_embed
import ./dashboard/skills as dashSkills
import ./dashboard/status
import ./dashboard/actions
import ./dashboard/server

export catalog.FetchFn
## The SSE event type lives in `arena.nim` so the race pipeline shares it.
export arena.SseEmit
export deps
export static_embed
export dashSkills
export status
export actions
export server

# ---------------------------------------------------------------------------
# Live wiring: the lazy browser-gateway agent behind the chat/session
# seams. Built on first chat (like `browser_agent.get_agent`) and owned
# by the `WakuBox` — never a process global — so a failed build (no
# keys) surfaces as a chat error while the page itself keeps serving.

# `WakuBox` is declared above `DashboardDeps`, which owns one (see above).

proc pluginGraphTurn*(plugin: LoadedPlugin,
    extraNotify: Observer = nil): GraphTurn =
  ## One `plugin:<name>` graph as a `Waku.graphTurn`.
  ##
  ## `extraNotify` is fanned to every engine event alongside the turn's
  ## own observer, even when that one is nil — the `run_graph` launcher
  ## passes the tracer there, so a plugin graph launched from chat lands
  ## in the trace (and in `/api/data` runs, like gather does) instead of
  ## running unobserved. Nil keeps today's behaviour for a caller whose
  ## own turn observer already carries every event.
  ##
  ## Each binding gets its own handle (`nextHostHandle`), so two bindings can
  ## never share a live input; the gateway re-binds every turn, and a binding
  ## reused across turns is still safe because the host writes and removes
  ## the live entry around each node call (`beginHostCall`) and the turn
  ## expires the handle when the run is over (`expireHandle`).
  ##
  ## The answer contract is the one `triageGraphTurn` uses: a `result`
  ## object or a `reply` string answers, and no answer at all returns
  ## `(false, …)` so `respond` falls open to the plain loop. A plugin graph
  ## can therefore only ever add a reply, never lose one. `stream` is
  ## accepted and unused on purpose: a plugin node returns one patch, so its
  ## text arrives whole instead of streaming.
  ##
  ## One handle lives for one turn: every node and router call retires its own
  ## live entry (`beginHostCall`/`endHostCall`), and `expireHandle` closes the
  ## window a run can leave open — a graph that stopped between nodes — so a
  ## later turn cannot read this turn's input through the same handle.
  let handle = nextHostHandle()
  result = proc(userMessage: string, notify: Observer,
                stream: bool): tuple[answered: bool, res: LoopResult] =
    var state = %*{"message": userMessage}
    try:
      discard runGraph(buildPluginGraph(plugin, plugin.nodes, handle), state,
                       compose(notify, extraNotify))
    finally:
      expireHandle(handle)
    if state.jget("result").kind == JObject:
      let r = state["result"]
      var calls: seq[JsonNode] = @[]
      if r.jget("tool_calls").kind == JArray:
        for c in items(r["tool_calls"]):
          calls.add(c)
      return (true, LoopResult(reply: r.jget("reply").getStr(),
                               toolCalls: calls,
                               iterations: r.jget("iterations").getInt(1)))
    if state.jget("reply").kind == JString:
      return (true, LoopResult(reply: state["reply"].getStr(),
                               toolCalls: @[], iterations: 1))
    return (false, LoopResult())

proc liveProcessEnv*(): Table[string, string] =
  ## The process environment as a table, for the callers that accept an
  ## env table when no server table exists (in-process dashboard checks).
  result = initTable[string, string]()
  for k, v in envPairs():
    result[k] = v

proc bindTriageTurn*(w: Waku): GraphTurn =
  ## The one always-triage binder every door shares: CLI startup and its
  ## per-turn rebuild, the dashboard's `ensureWaku`/`liveChatStreamFn`,
  ## the gateway agents, and the `/triage` slash. It builds the roster
  ## from the runnable inventory (`workflowNames()` builtins plus every
  ## loaded plugin graph and installed skill, gate-checked by
  ## `agentRoster`, which also folds in the builtin workers) and binds
  ## `triageGraphTurn` with the live delegate seam, so every offered
  ## route has a worker behind it. The trace id is read per call through
  ## the captured agent, so an empty `tracer.turnId` at bind time is not
  ## a race. Never raises: any binder failure answers nil, and the
  ## caller leaves the seam nil so the turn fails open to the plain loop.
  try:
    let entries = inventoryEntries(workflowNames(),
      skillStatusesFor(w.settings.home, bundledSkillDirs()))
    let roster = agentRoster(entries)
    # A mutable local the closures capture (heap-kept with them, the
    # `buildCliApp` pattern): `runFullTurn` takes a `var Waku`, which an
    # immutable by-value parameter cannot give it.
    var agent = w
    # S18: this binder knows the offered routes (quick/full plus the
    # whole runnable roster, the same list `triageGraphTurn` offers
    # the gate). Refresh the wired decision's routes cell from it and
    # hand the binder an adapter over the agent's per-turn decision
    # cache, so a decision-resolved route skips classify's own call.
    # A bare agent (no wireMemory) has neither cell nor seam: both
    # stay nil-guarded and the graph is today's exactly.
    if not agent.session.decisionRoutesCell.isNil:
      agent.session.decisionRoutesCell.routes = @["quick", "full"] & roster
    var decisionAdapter: proc(message: string): TurnDecision {.closure.} =
      nil
    if not agent.session.decisionFor.isNil:
      decisionAdapter =
        proc(m: string): TurnDecision {.closure.} =
          agent.session.decisionFor(m, nil)
    result = triageGraphTurn(w.client, w.settings.smallModel,
      w.settings.home,
      proc(st: JsonNode, n: Observer, strm: bool): LoopResult =
        agent.runFullTurn(st.jget("message").getStr(), n, strm),
      roster,
      liveDelegateFor(roster, getAppFilename(),
        proc(): string = agent.tracer.turnId, defaultWorkerRunner,
        extra = pluginWorkerNames(roster),
        contextFn = proc(msg: string): string =
          if agent.session.retrieve.isNil: "" else: agent.session.retrieve(msg, nil)),
      decisionFor = decisionAdapter)
  except CatchableError:
    result = nil

proc ensureWaku*(box: WakuBox) =
  ## Build the shared agent once: settings → providers → client → db,
  ## with the always-triage door bound (the `buildCliApp` shape,
  ## lazy). Records the error instead of raising, so the dashboard can
  ## answer the chat with it.
  if box.built:
    return
  box.built = true
  try:
    var s = box.settings
    let key = if box.apiKey.len > 0: box.apiKey else: getEnv("WAKU_API_KEY")
    let client = clientFor(s, box.providers, key, box.dotenvPath)
    box.settings = s
    let db = connectDb(s.home)
    box.waku = newWaku(s, client, db)
    var liveEnv = initTable[string, string]()
    for k, v in envPairs():
      liveEnv[k] = v
    # The run_graph seams, read live per call: gather always, plus
    # every loaded plugin with its tool/fetch verdict. The registry
    # is built before plugins load (below), so nothing snapshots.
    let listRunnable: RunnableFn = proc(): seq[RunnableGraph] {.closure.} =
      result.add((name: "gather", needsTools: false))
      for pname in pluginGraphNames():
        let bare = if pname.startsWith(pluginGraphPrefix):
          pname[pluginGraphPrefix.len .. ^1] else: pname
        let plugin = findLoadedPlugin(bare)
        if plugin.isNil:
          continue
        # needsTools is the run_graph experimental gate's input, read
        # straight off the manifest (pluginNeedsTools) — NOT the
        # delegation eligibility verdict, which T3 widened to the
        # subset-registry boundary; deriving it from eligibility
        # would silently drop the gate (see plugins.nim).
        result.add((name: pname,
          needsTools: pluginNeedsTools(plugin.nodes)))
    let runGraph: GraphRunFn = proc(name, message: string): string {.closure.} =
      if name == "gather":
        let state = runGather(box.waku)
        let draft = state.jget("draft_path").getStr()
        let digest = state.jget("digest").getStr()
        result = "gather finished." &
          (if draft.len > 0: " Morning draft filed at " & draft & "."
           else: " No draft was filed (nothing to propose).") &
          "\n" & digest[0 ..< min(2000, digest.len)]
      else:
        let bare = if name.startsWith(pluginGraphPrefix):
          name[pluginGraphPrefix.len .. ^1] else: name
        let plugin = findLoadedPlugin(bare)
        if plugin.isNil:
          return "Unknown graph '" & name & "' (not loaded)."
        let (answered, res) = pluginGraphTurn(
          plugin, box.waku.tracer.tracerEvent())(message, nil, false)
        if not answered:
          return "Graph '" & name & "' ran but produced no answer " &
            "(no reply/result in its final state)."
        result = if res.reply.len > 0: res.reply
          else: "(graph ran but returned no reply text)"
    box.waku.tools = buildRegistry(db, s.home, s, liveSearchFetch,
      liveGhRun, livePiSeams(s.home, s.provider, s.model),
      liveAppleSeams(), box.waku.facts, box.waku.episodes,
      mcpRegistryTools(s.home, liveEnv,
        getTime().toUnix(), liveStdioFactory(), liveHttpPostFn()),
      browseFetch = liveBrowseFetch, listRunnable = listRunnable,
      runGraph = runGraph)
    # Step 3: the host table plugins call back into, then every
    # `.waku/plugins/*.so` registered as `plugin:<name>` — the same wiring
    # `buildCliApp` does, so a gateway reusing this box gets it too.
    box.waku.hostFns = newHostTable(client, box.waku.tools, s.model)
    discard loadPluginGraphs(pluginDir(s.home), addr box.waku.hostFns[])
    wireMemory(box.waku, s, db, client, bundledSkillDirs())
    # The always-triage door, through the one shared binder, so a
    # gateway (or a build that never rebinds per turn) still runs the
    # agent route. A binder failure leaves the seam nil: fail-open.
    box.waku.graphTurn = bindTriageTurn(box.waku)
    box.waku.session.sessionId =
      if box.sessionId.len > 0: box.sessionId
      else: "dashboard-" & format(now(), "yyyyMMdd-HHmmss")
  except CatchableError as exc:
    box.buildError = errorText(exc)

proc donePayload*(box: WakuBox, res: LoopResult, gate, cons, route,
                  triageEv: JsonNode, latencyMs: int,
                  agents: JsonNode = nil,
                  turnId: string = ""): JsonNode =
  ## The terminal `done` event both chat doors share (the non-streaming
  ## `chat` keeps the final one — the one-implementation rule from
  ## Python). Tool outputs classify ok/error (the `warn` middle state
  ## has no seam in `app.statusOf`, so warn-ish outputs read ok).
  ##
  ## `turn_id` at the top level (chat-waterfall-link T1): the live card's
  ## "View waterfall" link reads it, so it cannot ride only inside the
  ## receipt. Precedence: the caller's `turnId` (the stream door passes
  ## the receipt's id — by emit time `endTurn` has already reset the
  ## tracer), then a turn still open on the tracer, then `res.turnId`
  ## (B8: stamped by `respond` from the meta snapshot, so it survives a
  ## receipt that never landed), then the receipt's own id. Nowhere
  ## named — slash doors, older literals — it reads "" and the
  ## frontend draws no link.
  let quick = route.kind == JObject and
    route.jget("target").getStr() == "quick_reply"
  var tools = newJArray()
  for c in res.toolCalls:
    let output = c.jget("output").getStr()
    var summary = output.split(". ")[0]
    if summary.len > 120:
      summary = summary[0 ..< 120]
    tools.add(%*{"tool": c.jget("tool").getStr(),
                   "args": c.jget("args"), "output": output,
                   "status": statusOf(output), "summary": summary})
  var gateObj: JsonNode = newJNull()
  if gate.kind == JObject:
    gateObj = %*{"decision": gate.jget("decision"),
                   "reason": gate.jget("reason")}
  var graphObj: JsonNode = newJNull()
  if route.kind == JObject:
    graphObj = %*{"workflow": route.jget("workflow").getStr("triage"),
      "route": %(if quick: "quick" else: "full"),
      "target": route.jget("target").getStr(),
      "reason": (if triageEv.kind == JObject: triageEv.jget("reason")
                   else: %"")}
  var consObj: JsonNode = newJNull()
  if cons.kind == JObject:
    consObj = %*{"new_facts": cons.jget("new_facts")}
  let effTurnId =
    if turnId.len > 0: turnId
    elif not box.waku.tracer.isNil and box.waku.tracer.turnId.len > 0:
      box.waku.tracer.turnId
    elif res.turnId.len > 0: res.turnId
    elif res.receipt.kind == JObject:
      res.receipt.jget("turn_id").getStr()
    else: ""
  %*{"reply": res.reply, "gate": gateObj, "graph": graphObj,
     "tools": tools, "consolidation": consObj,
     "agents": (if agents != nil: agents else: newJArray()),
     "iterations": res.iterations, "latency_ms": latencyMs,
     "model": (if quick: box.waku.settings.smallModel
                 else: box.waku.settings.model),
     "receipt": res.receipt, "turn_id": effTurnId}

type
  SlashConnectFn* = proc(arg, home: string): string {.closure.}
    ## `/connect <name>` without a turn: tests stub the reply, the
    ## binary signs in for real (nil below builds the live seams).
  SlashWorkflowFn* = proc(arg: string, emit: SseEmit): JsonNode {.closure.}
    ## One named workflow run: the state `composeWorkflowDone` renders.
    ## Nil runs the live wiring over `box`.

proc liveSlashConnect*(arg: string, box: WakuBox): string =
  ## `/connect` inside the chat: the dashboard runs on your machine, so
  ## the browser flow happens in-process — no shell, no terminal. Same
  ## live adapters `runConnectCmd` wires for the CLI.
  if arg.len == 0:
    return connectUsage()
  var env = initTable[string, string]()
  for k, v in envPairs():
    env[k] = v
  let nowUnix = getTime().toUnix()
  let google = GoogleSeams(openBrowser: openBrowserLive,
    listenLoopback: listenGoogleLoopbackLive, exchange: exchangeGoogleLive,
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
      (ok, msg,
        if ok: mcpIdentity(authFilePath(home, name), nowUnix) else: "")
  return connectIntegration(arg, box.settings.home, google, signIn)

proc runSlashCommand*(message: string, box: WakuBox, emit: SseEmit,
    connect: SlashConnectFn = nil, gather: SlashWorkflowFn = nil,
    triage: SlashWorkflowFn = nil): bool =
  ## A leading `/command` from the chat box, answered without a turn.
  ## False when the message is not a command — the caller runs its turn.
  ## Runners are injected so tests never build an agent or a browser;
  ## nil runs the live wiring over `box`.
  let (isCmd, name, arg) = parseCommand(message)
  if not isCmd:
    return false
  proc doneOk(reply: string): JsonNode =
    %*{"reply": reply, "tools": newJArray(), "iterations": 0,
        "latency_ms": 0, "gate": newJNull()}
  if name == "connect":
    let reply =
      if connect != nil: connect(arg, box.settings.home)
      else: liveSlashConnect(arg, box)
    emit("done", doneOk(reply))
    return true
  if name in ["graphs", "help", "?"]:
    emit("done", doneOk(describeCommands()))
    return true
  let t0 = now()
  let ms = proc(): int = int((now() - t0).inMilliseconds)
  proc fail(reply: string) =
    emit("done", %*{"reply": reply, "tools": newJArray(),
                       "iterations": 0, "gate": newJNull()})
  if name == "gather":
    var state: JsonNode
    try:
      if gather != nil:
        state = gather(arg, emit)
      else:
        box.ensureWaku()
        if box.buildError.len > 0:
          emit("done", %*{"error": box.buildError})
          return true
        state = runGather(box.waku,
          proc(kind: string, ev: JsonNode) {.closure.} = emit(kind, ev))
      if arg.len > 0:
        state["ignored_argument"] = %arg
    except CatchableError as exc:
      fail("`/gather` failed: " & errorText(exc))
      return true
    emit("done", composeWorkflowDone(state, "gather", ms()))
    return true
  if name == "triage":
    if arg.len == 0:
      emit("done", doneOk(triageUsage))
      return true
    var state: JsonNode
    try:
      if triage != nil:
        state = triage(arg, emit)
      else:
        box.ensureWaku()
        if box.buildError.len > 0:
          emit("done", %*{"error": box.buildError})
          return true
        let turn = bindTriageTurn(box.waku)
        if turn.isNil:
          state = %*{"digest": "", "answered": false}
        else:
          let (answered, res) = turn(arg,
            proc(kind: string, ev: JsonNode) {.closure.} = emit(kind, ev),
            true)
          state = %*{"digest": res.reply, "answered": answered}
    except CatchableError as exc:
      fail("`/triage` failed: " & errorText(exc))
      return true
    emit("done", composeWorkflowDone(state, "triage", ms()))
    return true
  emit("done", doneOk(unknownCommandReply(name)))
  return true

proc liveProviderProbe*(providers: seq[Provider], home: string,
    fetch: catalog.FetchFn): ProbeFn =
  ## Port of `_provider_probe`: list this provider's models with no
  ## cache — a Save validates the candidate key/endpoint, never a
  ## cached result. A listed error raises, like Python's `ValueError`.
  result = proc(values: Table[string, string]) {.closure.} =
    var name = ""
    for p in providers:
      if p.keyEnv.len > 0 and values.hasKey(p.keyEnv):
        name = p.name
        break
    if name.len == 0:
      return
    let listed = listModels(CatalogSettings(home: home, provider: name,
      model: "", smallModel: "", baseUrl: "", apiKey: ""), providers,
      fetch, onlyProvider = name, useCache = false)
    if listed.jget("error").getStr().len > 0:
      raise newException(ValueError, listed.jget("error").getStr())

proc closeQuietly(sock: Socket) =
  ## Close without ever raising, so a `finally` that calls it cannot
  ## swallow whatever was unwinding (the `test_tls` finally-shape gate
  ## scans for `except` inside `finally` blocks and fails on it).
  try:
    sock.close()
  except OSError:
    discard

proc liveProbes*(): Table[string, ProbeFn] =
  ## The portable connection probes: Tavily (one search call), OTLP
  ## (one TCP dial), GitLab (`GET /api/v4/user`) and the two Apple
  ## automation checks. Notion needs its SDK and Google Calendar needs
  ## its API client — both stay honestly unprobed, like the dashboard says.
  result["tavily"] =
    proc(values: Table[string, string]) {.closure.} =
      let key = values.getOrDefault("TAVILY_API_KEY", "")
      let body = $(%*{"api_key": key, "query": "health check",
                       "max_results": 1})
      let (ok, text) = liveSearchFetch(tavilyUrl, "POST", body, "")
      if not ok:
        raise newException(ValueError,
          "Tavily unreachable (network or TLS): " & text)
      try:
        discard parseJson(text)
      except JsonParsingError as exc:
        raise newException(ValueError, "Tavily answered badly: " &
          exc.msg)
  result["otel"] =
    proc(values: Table[string, string]) {.closure.} =
      var endpoint = values.getOrDefault("OTEL_EXPORTER_OTLP_ENDPOINT",
        "").strip()
      if "://" in endpoint:
        endpoint = endpoint.split("://", 1)[1]
      for bad in ["/", "?", "#", "@"]:
        if bad in endpoint:
          raise newException(ValueError,
            "OTLP endpoint must be host:port (for example localhost:4317)")
      let parts = endpoint.split(':')
      if parts.len != 2:
        raise newException(ValueError,
          "OTLP endpoint must be host:port (for example localhost:4317)")
      var port = 0
      try:
        port = parseInt(parts[1])
      except ValueError:
        raise newException(ValueError,
          "OTLP endpoint must be a valid host:port")
      if parts[0].len == 0 or port <= 0 or port > 65535:
        raise newException(ValueError,
          "OTLP endpoint must be host:port (for example localhost:4317)")
      var sock = newSocket()
      try:
        sock.connect(parts[0], Port(port), timeout = 3000)
      except OSError as exc:
        closeQuietly(sock)
        raise newException(ValueError,
          "OTLP collector refused: " & exc.msg)
      finally:
        closeQuietly(sock)
  result["apple_calendar"] =
    proc(values: Table[string, string]) {.closure.} =
      if hostOS != "macosx":
        raise newException(ValueError, "Apple Calendar probe is macOS-only.")
      let script = "tell application \"Calendar\"\n" &
        "  repeat with cal in calendars\n" &
        "    try\n" &
        "      if writable of cal then return name of cal\n" &
        "    end try\n" &
        "  repeat\nend tell\nreturn \"\""
      let res = runProcess(@["osascript", "-e", script],
        timeoutSec = 15)
      if res.timedOut:
        raise newException(ValueError,
          "Apple Calendar probe timed out after 15s; Calendar.app may " &
          "be slow or waiting for Automation permission.")
      if res.code != 0:
        let detail = res.stderr.strip()
        raise newException(ValueError, "Apple Calendar probe failed: " &
          (if detail.len > 0: detail[0 ..< min(200, detail.len)]
           else: "failed"))
      if res.stdout.strip().len == 0:
        raise newException(ValueError,
          "Apple Calendar has no writable calendars.")
  result["apple_tools"] =
    proc(values: Table[string, string]) {.closure.} =
      if hostOS != "macosx":
        raise newException(ValueError, "Apple Tools probe is macOS-only.")
      var failures: seq[string] = @[]
      for app in probeApps:
        let res = runProcess(@["osascript", "-e",
          "tell application \"" & app & "\" to return version"],
          timeoutSec = 8)
        if res.timedOut or res.code != 0:
          let detail = if res.timedOut: "timed out"
                       else: res.stderr.strip()
          failures.add(app & ": " & detail)
      if failures.len > 0:
        raise newException(ValueError, "Apple Tools probe failed: " &
          failures.join("; "))
  # GitLab: the row's own probe (GET $base/user), so the card's test button
  # and the tool agree on what "connected" means. The seam is the live GET;
  # tests inject their own probe table instead of reaching this one.
  result["gitlab"] = gitlabProbe(liveGitlabGet)

proc liveGraphStream*(box: WakuBox, payload: JsonNode,
    emit: SseEmit) =
  ## Port of `graph_stream`: run the named workflow, streaming the
  ## engine's own events (never node output, so a digest cannot leak
  ## into a frame), then done. Unknown names answer honestly, like the
  ## pinned-but-later routes.
  let name = jsonStr(payload.jget("workflow")).strip()
  if name != "gather" and name != "triage":
    emit("done", %*{"error": "unknown workflow '" & name & "'"})
    return
  box.ensureWaku()
  if box.buildError.len > 0:
    emit("done", %*{"error": box.buildError})
    return
  proc forward(kind: string, ev: JsonNode) {.closure.} = emit(kind, ev)
  try:
    if name == "gather":
      let state = runGather(box.waku, forward)
      emit("done", %*{"workflow": name,
        "digest": state.jget("digest").getStr()[0 ..< min(4000,
          state.jget("digest").getStr().len)],
        "draft_path": state.jget("draft_path").getStr(),
        "errors": state.jget("errors")})
    else:
      emit("done", %*{"workflow": name, "digest": triageUsage,
        "draft_path": "", "errors": newJObject()})
  except CatchableError as exc:
    emit("done", %*{"error": errorText(exc)})

proc liveChatStreamFn*(box: WakuBox): ChatStreamFn =
  ## `chat_stream` against the live agent: gate/tool/text events as they
  ## happen (the browser lights the diagram from these), then done.
  ##
  ## The triage seam is re-bound EVERY turn, once the agent exists and
  ## before `respond` reads it: `bindTriageTurn` rebuilds the roster
  ## from the live inventory, so a plugin installed since the last turn
  ## is offered on this one — the per-turn pattern the CLI and the
  ## gateways share. A binder failure leaves the seam nil: fail-open.
  result = proc(message: string, emit: SseEmit) {.closure.} =
    if runSlashCommand(message, box, emit):
      return
    box.ensureWaku()
    if box.buildError.len > 0:
      emit("done", %*{"error": box.buildError})
      return
    box.waku.graphTurn = bindTriageTurn(box.waku)
    var gate: JsonNode = newJNull()
    var cons: JsonNode = newJNull()
    var route: JsonNode = newJNull()
    var triageEv: JsonNode = newJNull()
    var delegations: seq[JsonNode] = @[]
    var completions: seq[JsonNode] = @[]
    var costs: seq[JsonNode] = @[]
    var failedAgents: seq[string] = @[]
    proc observer(kind: string, ev: JsonNode) =
      if kind == "gate":
        gate = ev
      elif kind == "consolidation":
        cons = ev
      elif kind == "route":
        route = ev
      elif kind == "triage":
        triageEv = ev
      elif kind == "delegation":
        delegations.add(copy(ev))
      elif kind == "worker_done" or kind == "worker_error":
        completions.add(copy(ev))
        if kind == "worker_error":
          failedAgents.add(ev.jget("agent").getStr())
      elif kind == "delegation_error":
        failedAgents.add(ev.jget("agent").getStr())
      elif kind == "cost":
        var model = ev.jget("model").getStr()
        if model.len == 0:
          model = box.waku.tracer.model
        let usage = if ev.jget("usage").kind == JObject: ev.jget("usage")
          else: ev
        let dollars = llmCost(box.waku.tracer.provider, model, usage)
        costs.add(%*{"agent": ev.jget("agent").getStr(),
          "trace_id": ev.jget("trace_id").getStr(),
          "turn_id": ev.jget("turn_id").getStr(),
          "cost_usd": dollars})
      emit(kind, ev)
    let t0 = now()
    try:
      let res = box.waku.respond(message, observer, "dashboard", true)
      # chat-waterfall-link T1: `respond` ended the turn, so the tracer's
      # `turnId` is already reset here — the receipt still carries the id
      # (the tracer is the fallback for a door that emits mid-turn).
      emit("done", donePayload(box, res, gate, cons, route, triageEv,
        int((now() - t0).inMilliseconds),
        doneAgents(delegations, completions, costs, failedAgents),
        turnId = (if res.receipt.kind == JObject:
                    res.receipt.jget("turn_id").getStr()
                  else: box.waku.tracer.turnId)))
    except CatchableError as exc:
      emit("done", %*{"error": errorText(exc)})

proc liveChatFn*(box: WakuBox,
    envOf: proc(): Table[string, string] {.closure.} = nil): ChatFn =
  ## `chat` against the live agent: drive the streaming turn, keep done.
  ## A leading `/command` is answered by the slash table inside the
  ## stream (node events pass through, only `done` is kept).
  ## `envOf` is the same selector table the stream re-resolves against
  ## each turn.
  result = proc(message: string): JsonNode {.closure.} =
    # No eager `ensureWaku` here: the stream answers `/command` without
    # an agent, and builds it (or its error) only when a turn needs one
    # — the one-implementation rule from Python's shared accumulator.
    var final: JsonNode = newJObject()
    proc collect(kind: string, ev: JsonNode) =
      if kind == "done":
        final = ev
    liveChatStreamFn(box)(message, collect)
    return final

proc liveSessionFn*(box: WakuBox): SessionFn =
  ## `session_action` against the live agent: `history` never touches it
  ## (direct db read, safe to poll); `new`/`switch` move its session.
  result = proc(payload: JsonNode): JsonNode {.closure.} =
    let action = jsonStr(payload.jget("action"))
    if action == "history":
      let sid = jsonStr(payload.jget("id"))
      let sidOr = if sid.len > 0: sid else: "default"
      return %*{"ok": true, "session_id": sidOr,
                  "history": threadHistory(box.settings.home, sidOr)}
    box.ensureWaku()
    if box.buildError.len > 0:
      return %*{"error": box.buildError}
    if action == "new":
      let sid = "s-" & format(now(), "yyyyMMdd-HHmmss")
      box.waku.session.startNew(sid)
      return %*{"ok": true, "session_id": sid, "history": newJArray()}
    if action == "switch":
      let sid = jsonStr(payload.jget("id"))
      let sidOr = if sid.len > 0: sid else: "default"
      box.waku.session.switch(sid)
      return %*{"ok": true, "session_id": sidOr, "history":
        threadHistory(box.waku.settings.home, sidOr)}
    return %*{"error": "unknown action " & action}

proc liveVoiceFn*(envOf: proc(): Table[string, string] {.closure.} = nil,
    run: RunCommandFn = nil): VoiceFn =
  ## `voice` against the external STT engine: the browser already sends a
  ## WAV blob, so this writes it to a temp file and runs
  ## `WAKU_STT_COMMAND` over it, like `waku voice` does. Empty audio and
  ## a missing command answer an honest JSON error (never a 500); an
  ## engine failure carries the redacted `engineFailure` line. `envOf` is
  ## the server's live env table when one exists (a Connections save
  ## applies to the next transcription), the process environment
  ## otherwise. `run` is the injectable engine seam (tests script it);
  ## nil means the live subprocess.
  result = proc(raw: string): JsonNode {.closure.} =
    if raw.len == 0:
      return %*{"error": "no audio received"}
    let env = if envOf.isNil: liveProcessEnv() else: envOf()
    let command = env.getOrDefault("WAKU_STT_COMMAND", "").strip()
    if command.len == 0:
      return %*{"error": externalSttMissing}
    let tmp = getTempDir() / ("waku-voice-dash-" & $getCurrentProcessId() &
      "-" & $toUnix(getTime()) & "-" & $getMonoTime().ticks & ".wav")
    try:
      writeFile(tmp, raw)
    except CatchableError as exc:
      return %*{"error": "transcription failed: " & errorText(exc)}
    try:
      let engine = if run.isNil: runCommandLive else: run
      return %*{"text": externalStt(engine, command, tmp)}
    except CatchableError as exc:
      return %*{"error": errorText(exc)}
    finally:
      discard tryRemoveFile(tmp)

proc liveCatalogFetch*(url, key: string): string =
  ## The catalog `FetchFn` with a live client: stdlib GET with a 15s
  ## timeout. Non-2xx raises, like the transport — `listModels` turns it
  ## into the listed=false shape, never a 500. The client comes from
  ## `http.nim`'s one helper, so a catalog URL gets the TLS context in a
  ## `-d:wakuTls` build.
  var client = newTlsHttpClient(timeout = 15000)
  try:
    if key.len > 0:
      client.headers = newHttpHeaders({"Authorization": "Bearer " & key})
    return client.getContent(url)
  finally:
    client.close()

proc findStaticDir*(): string =
  ## Locate the dashboard frontend in a checkout, trying the caller's
  ## working directory first (repo checkout layout) and the binary
  ## directory last — the same shape as the provider-registry lookup in
  ## `waku.nim`. `""` when no checkout is on disk anywhere: that is the
  ## shipped-binary case, and the compile-time embed answers the SPA
  ## routes instead of the filesystem.
  for candidate in ["data/static", "../data/static",
      "../../data/static"]:
    if dirExists(candidate):
      return candidate
  let besideBin = getAppDir() / "static"
  if dirExists(besideBin):
    return besideBin
  ""

proc memoryExampleFor*(staticDir: string): string =
  ## The shipped probe fixture next to a checkout's static dir
  ## (`<repo>/evals/memory_arena.json`), or "" in a bare binary — then
  ## `/api/memory-arena` answers `available: false`, like the pip wheel
  ## that never shipped `evals/`. With no checkout there is no directory
  ## to walk up from, so the same two levels are measured from the
  ## working directory: the spot a developer's checkout runs in.
  let root = if staticDir.len > 0: staticDir else: "."
  let cand = normalizedPath(root / ".." / ".." / "evals" /
    "memory_arena.json")
  if fileExists(cand): cand else: ""

proc liveGraphStreamFn*(box: WakuBox): GraphStreamFn =
  ## The `GraphStreamFn` seam over `liveGraphStream`.
  result = proc(payload: JsonNode, emit: SseEmit) {.closure.} =
    liveGraphStream(box, payload, emit)

proc buildDashboardDeps*(providers: seq[Provider], settings: Settings,
                         dotenvPath: string): DashboardDeps =
  ## Live deps for the server: process env as the table, live catalog
  ## fetch, the lazy agent box behind the chat/session/graph seams, and
  ## the live connection probes. No network, no disk writes, no agent
  ## build here — first chat (or race, or probe) pays.
  var env = initTable[string, string]()
  for k, v in envPairs():
    env[k] = v
  let box = WakuBox(providers: providers, dotenvPath: dotenvPath,
    settings: settings)
  let staticDir = findStaticDir()
  # S14d: `skill_graph_propose` drafts with the dashboard's own model call,
  # built from the configured provider the way the turn judge is
  # (`makeLiveTurnJudge` in `serveDashboardCmd`). The arena box here carries
  # only what a one-prompt call reads — the home for the ledger, the
  # registry rows and the key lookup — so it stays free of the contest
  # seams (github, apple, MCP, the Jev caller) the process entry builds for
  # a race. No provider means nil: the route answers its honest "no model
  # backend" sentence rather than drafting against a provider nobody
  # configured.
  var draftFn: SkillGraphDraftFn = nil
  if settings.provider.len > 0:
    draftFn = makeLiveSkillGraphDraft(ArenaDeps(home: settings.home,
      providers: providers, dotenvPath: dotenvPath,
      apiKey: settings.apiKey), settings.provider)
  DashboardDeps(home: settings.home, staticDir: staticDir, box: box,
    provider: settings.provider, model: settings.model,
    smallModel: settings.smallModel, baseUrl: settings.baseUrl,
    apiKey: settings.apiKey, providers: providers, env: env,
    fetch: liveCatalogFetch, today: "", nowIso: "",
    dotenvPath: dotenvPath, hostOs: "", chatFn: liveChatFn(box),
    chatStreamFn: liveChatStreamFn(box),
    graphStreamFn: liveGraphStreamFn(box), voiceFn: liveVoiceFn(),
    sessionFn: liveSessionFn(box), revealProbe: nil, revealOpen: nil,
    raceFn: nil, judgeFn: nil, turnJudgeFn: nil, skillGraphDraftFn: draftFn,
    memoryRunFn: nil, judgmentRaceFn: nil,
    hostedListFn: nil, hostedWipeFn: nil,
    judgmentSuites: suiteList(allSuites()),
    memoryExample: memoryExampleFor(staticDir), store: nil,
    probes: liveProbes(),
    providerProbe: liveProviderProbe(providers, settings.home,
      liveCatalogFetch),
    rebuild: nil, gatewayReload: nil,
    gatewayStatus: nil)

# ---------------------------------------------------------------------------
# Gateway supervision (7d2-3) — the supervisor `dashboard.py::main` builds,
# the seams the connections panel reads, and the ONE serve loop that stands
# in for the three threads Python gives this process.
#
# Python builds `GatewaySupervisor({"telegram": start_telegram, ...},
# {key: field names for the gateway rows})`, registers its `status` as the
# status provider and its `reconcile` as the reloader, reconciles before
# `serve_forever()` and shuts down after. The port does the same with
# `gateway.nim`'s `Supervisor`, the three 7d1/7d2 starters, and
# `integrations.gatewayEnvFields` for the fields — the same registry table
# the panel renders, so a row and its fingerprint cannot drift apart.
#
# What an idle pass pays is `dashboardIdleWaitMs`, grown per empty telegram
# poll up to a ceiling (`telegramIdleWaitMs`): Python's poller waits inside
# a long-poll on its own thread, and this loop's `timeout=0` poll would
# otherwise ask Telegram four times a second all day.
#
# The three differences are all the price of one thread, all documented at
# the proc that owns them: `gatewayTick` pumps telegram's long-poll and one
# step of the Discord gateway between browser requests (Python runs both on
# daemon threads), `multiplexServe` answers the WhatsApp webhook off the
# same loop (`TakeConn`), and every take is a select with a bounded wait so
# a pass never parks. A gateway TURN still blocks the dashboard while it
# runs — the posture 8b already accepted for streaming chat turns.

const
  telegramStartingLine* = "(telegram) starting:"
    ## Python's `start_in_background` first line, printed by the wiring here
    ## (7d1's `telegramStarter` deliberately stays about the lifecycle).
  discordStartingLine* = "(discord) starting:"
    ## The same line for the Discord gateway.
  discordDialBudget* = 5
    ## Consecutive dials one supervised gateway may burn before it stops
    ## itself. `discordServe` caps a command's dials the same way; here the
    ## cap keeps a gateway that accepts and drops every session from
    ## re-dialling every pass forever, which is the same hot-loop shape
    ## that cap exists to prevent.
  discordDialBudgetLine* = "(discord) gave up after " & $discordDialBudget &
    " connections in a row — save the settings or restart the dashboard"
    ## Said once, plainly, when the budget runs out (the panel reads the
    ## stopped handle; this line says why nobody is answering).
  gatewayTickPollTimeout* = 0
    ## The dashboard's telegram long-poll, in seconds: ZERO, so a poll
    ## returns whatever Telegram already has and never holds a browser
    ## request behind a server-side wait. Python's poller thread can afford
    ## its 30 (and PTB's 10); a tick between requests cannot.
  dashboardIdleWaitMs* = 250
    ## What a pass that found nothing pays before looking again. This is the
    ## sleep that stands in for "three threads": a burst of requests is
    ## drained back-to-back (a pass that served one skips the wait), and an
    ## idle pass pays this until `telegramIdleWaitMs` grows it.
  telegramBackoffFactor* = 2
    ## How much longer each FURTHER empty telegram poll makes an idle pass
    ## wait. Python never needed it: its poller is a thread blocked in a
    ## 30-second long-poll, so an idle bot waits inside `getUpdates` instead
    ## of asking again. The dashboard's poll is `timeout=0` between browser
    ## requests, so an idle bot asks about updates four times a second all
    ## day — which is what this stops, at the cost of latency nobody
    ## notices on an idle bot (Telegram queues the update; the poll finds
    ## it).
  telegramBackoffMaxMs* = 2000
    ## The ceiling on that wait: at most one `getUpdates` every two seconds,
    ## so an idle bot spends 30 requests a minute instead of 240. The cost of
    ## the ceiling is LATENCY and never a lost message — an update that
    ## arrives is still answered, within this window. A busy bot never pays
    ## it, because any activity resets the counter.
  discordTickTimeoutMs* = 250
    ## One read of the Discord socket per pass: long enough not to spin,
    ## short enough that a heartbeat's answer is on its way within a tick.

type
  GatewayRespondFn* = proc(source: string): RespondFn {.closure.}
    ## The agent turn for one named gateway. Built ONCE per rig (Python
    ## builds its runner inside `start_in_background`) and lazily per turn:
    ## a dashboard with no keys set never builds an agent, and a build
    ## failure surfaces as the turn's error instead of a dead gateway.
  GatewayHooks* = object
    ## Everything the supervised gateways reach outside this module. A
    ## process passes the real clients; a test passes recorded ones, so
    ## `nimble test` still opens zero sockets (the Bot API, the Graph API,
    ## the Discord REST client, the gateway dial and the webhook bind are
    ## all here).
    envOf*: proc(): Table[string, string] {.closure.}
      ## The credentials, read LIVE on every call — Python's `os.environ`,
      ## the same live mapping the connections panel writes. It is a seam
      ## and not a stored `Table` for one measured reason: a Nim `Table` is
      ## a VALUE whose assignment copies its buffer, so a rig holding a copy
      ## of the panel's env would go on reading the values it was built with
      ## — saving a brand-new bot token would reconcile against the table
      ## from startup and look like nothing had happened until a restart.
      ## Returning a fresh copy per call costs one header and buys the one
      ## property that matters: it is read where the panel writes it.
    logger*: LogFn
      ## The terminal mirror both `you › …` and every failure line uses.
    respond*: GatewayRespondFn
    telegramHttp*: TelegramHttpFn
    whatsappHttp*: WhatsappHttpFn
    discordHttp*: DiscordHttpFn
    discordDial*: DiscordDialFn
    openWebhook*: proc(host: string, port: int): Socket {.closure.}
      ## The webhook bind itself, so the bind-FAILURE path (a busy port,
      ## which Python's `start_in_background` also raises) is pinnable
      ## without a socket. Nil means the real bind; it raises `OSError`
      ## when the port is taken, and the supervisor reports that as the
      ## gateway's error and rolls the save back.
    now*: DiscordNowFn
      ## The heartbeat/spend clock; nil means `epochTime()`, like
      ## `discordRun`'s own default.
    webhookHost*: string
    webhookPort*: int
      ## Where the supervised WhatsApp listener binds — Python's
      ## `("0.0.0.0", 5000)`, kept as parameters so a second gateway (or a
      ## test) can move it.
  GatewayRig* = ref object
    ## One supervised dashboard: the supervisor, the three handles it
    ## supervises, their agent turns, and the three sockets the loop owns
    ## (browser listener, webhook listener, gateway socket). A `ref` because
    ## the seams outlive the call that built them and the handles' runners
    ## are mutated by turns.
    sup*: Supervisor
    hooks*: GatewayHooks
    logger*: LogFn
    telegram*: TelegramLive
    whatsapp*: WhatsappLive
    discord*: DiscordLive
    telegramTurn*: RespondFn
    whatsappTurn*: RespondFn
    discordTurn*: RespondFn
    browser*: Socket
    webhook*: Socket
    gateway*: DiscordWire
    discordIdleMs*: int
    discordDials*: int
    telegramEmptyPolls*: int
      ## CONSECUTIVE telegram polls that ran no turn, and what the idle wait
      ## is grown from. Counted where the poll runs and cleared by any
      ## gateway activity (a turn, a webhook request, a frame off the
      ## Discord socket) — the "consecutive" part is what keeps a bot that
      ## speaks every few minutes at the base cadence.
      ##
      ## A poll that never ran (nothing configured, a stopped poller) is not
      ## counted and clears nothing: no evidence, no verdict. The browser
      ## channel is deliberately NOT activity here — it is what this loop
      ## serves, not what the bot is doing, so a person refreshing the panel
      ## must not hand the bot back its four-polls-a-second cadence. The wait
      ## is a `select` over the listeners, so their request still wakes the
      ## loop the moment it lands, whatever the window says.
    schedulerAt*: int64
      ## The last Unix second the C2b ticker ran, so the loop pays at most
      ## one store read a second instead of one per pass. A minute is the
      ## smallest interval a task can have, so a second of slack costs a
      ## due task nothing.

proc loggerOf*(hooks: GatewayHooks): LogFn =
  ## The terminal mirror, or the plain stdout default every gateway command
  ## uses (`gatewayLog(nil)` in `waku.nim`) when no seam was injected.
  if hooks.logger.isNil:
    result = proc(line: string) = echo line
  else:
    result = hooks.logger

proc gatewayReportStatus*(report: GatewayReport): IntegrationStatus =
  ## Python's handle `status()` shape (`GatewayReport` → the panel's
  ## status): `CONNECTED` when the gateway is healthy, `ERROR` plus its
  ## message otherwise. No `installedButUnconfigured` here — a gateway
  ## that never became ready says so in the message (`"starting"`).
  if report.ok:
    return IntegrationStatus(state: connected)
  return IntegrationStatus(state: error, message: report.message)

proc closeWebhook(rig: GatewayRig) =
  ## The listener goes with the handle (`server_close()` in Python, folded
  ## into the stop seam): a webhook with no server behind it would answer
  ## requests the supervisor believes are stopped.
  if rig.webhook.isNil:
    return
  try:
    rig.webhook.close()
  except CatchableError:
    discard
  rig.webhook = nil

proc closeBrowser(rig: GatewayRig) =
  ## The browser listener goes too at shutdown: the loop has already
  ## returned, and leaving the port bound would make the next start walk
  ## past it for no reason.
  if rig.browser.isNil:
    return
  try:
    rig.browser.close()
  except CatchableError:
    discard
  rig.browser = nil

proc dropGateway(rig: GatewayRig) =
  ## The Discord connection goes with its handle, for the same reason the
  ## webhook listener does. Divergence worth naming: `DiscordWire` is the
  ## protocol's transport (a recv closure, a send closure and the read
  ## buffer) and has no `close` — the socket belongs to whoever dialled it,
  ## which `liveDiscordWire` documents. So dropping the reference is all
  ## the supervisor can do here, and all it needs to: a dropped wire is
  ## never pumped again, and the next dial opens its own socket.
  rig.gateway = nil
  rig.discordIdleMs = 0

proc stopHook*(rig: GatewayRig): StopFn =
  ## The supervisor's single `stop` seam, dispatched by key over 7d1's
  ## three adapters — and the one place a stopped gateway's sockets go,
  ## which is Python's `shutdown()` closing the server it started.
  result = proc(key: string) {.closure.} =
    case key
    of "telegram":
      telegramStopFn(rig.telegram)(key)
    of "discord":
      discordStopFn(rig.discord)(key)
      rig.dropGateway()
    of "whatsapp":
      whatsappStopFn(rig.whatsapp)(key)
      rig.closeWebhook()
    else:
      discard   # an unknown key has nothing to stop, like Python's `.get`

proc statusSeam(rig: GatewayRig): StatusFn =
  ## One `statusOf` for the supervisor's `reconcile`/`status`, over the
  ## three handle adapters. A raising status becomes an error report
  ## inside `supervisorStatus`, exactly like Python's `except`.
  result = proc(key: string): GatewayReport {.closure.} =
    case key
    of "telegram": telegramStatusFn(rig.telegram)(key)
    of "discord": discordStatusFn(rig.discord)(key)
    of "whatsapp": whatsappStatusFn(rig.whatsapp)(key)
    else: raise newException(CatchableError, "unknown gateway: " & key)

proc liveWebhookBind*(host: string, port: int): Socket =
  ## The real webhook bind: `0.0.0.0:5000` by default, exactly Python's
  ## `ThreadingHTTPServer(("0.0.0.0", 5000), handler)`. Raises `OSError`
  ## when the port is busy — the failure the supervisor is built to report.
  var listener = newSocket()
  try:
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(port), host)
    listener.listen()
  except CatchableError:
    if not listener.isNil:
      try:
        listener.close()
      except CatchableError:
        discard
    raise
  listener

proc openWebhook(rig: GatewayRig) =
  ## Bind the supervised webhook listener: Python's
  ## `ThreadingHTTPServer(("0.0.0.0", 5000), handler)` inside
  ## `start_in_background`, with the port's own two startup lines (the
  ## third, `Ctrl-C to stop.`, belongs to the standalone command — the
  ## dashboard has its own banner). A bind failure RAISES on purpose: the
  ## supervisor reports it as that gateway's error and rolls the previous
  ## instance back, which is what its docstring promises.
  let bindFn = if rig.hooks.openWebhook.isNil: liveWebhookBind
               else: rig.hooks.openWebhook
  rig.webhook = bindFn(rig.hooks.webhookHost, rig.hooks.webhookPort)
  rig.logger(listeningLine(rig.hooks.webhookHost, rig.hooks.webhookPort))
  rig.logger(webhookUrlLine)

proc env*(rig: GatewayRig): Table[string, string] =
  ## The credentials as they are RIGHT NOW (a fresh copy of what the panel
  ## has written). Reads always go through here — see `GatewayHooks.envOf`
  ## for why the rig stores no table of its own.
  rig.hooks.envOf()

proc rigStarter(rig: GatewayRig, key: string): StarterFn =
  ## The supervisor's starter for one gateway: the gateway's own 7d1/7d2
  ## adapter plus what only this wiring can do — build the agent turn the
  ## way `start_in_background` builds its runner (a FRESH one per start),
  ## print the startup lines it prints (a starter stays about the
  ## lifecycle), and bind the webhook socket on whatsapp. `false` is
  ## Python's `None` (not configured, quietly); a raising bind is the
  ## failure the supervisor reports and rolls back.
  result = proc(): bool {.closure.} =
    let turn = rig.hooks.respond(key)
    case key
    of "telegram":
      rig.telegramTurn = turn
      if not telegramStarter(rig.telegram, rig.env(), rig.telegramTurn,
          rig.hooks.telegramHttp, rig.logger)():
        return false
      rig.telegramEmptyPolls = 0    # a fresh poller owes nobody a backoff
      rig.logger(telegramStartingLine)
      rig.logger(posture(parseAllowedIds(
        rig.env().getOrDefault("TELEGRAM_ALLOWED_USER", ""))))
      return true
    of "discord":
      if not discordStarter(rig.discord, rig.env())():
        return false
      rig.discordTurn = turn
      rig.logger(discordStartingLine)
      rig.logger(describePosture(
        parseDiscordIds(rig.env().getOrDefault("DISCORD_ALLOWED_USER", "")),
        parseDiscordIds(rig.env().getOrDefault("DISCORD_ALLOWED_CHANNEL", "")),
        rig.env().getOrDefault("DISCORD_HOME", ""),
        rig.env().getOrDefault("DISCORD_MAX_TURNS_PER_HOUR", "30")))
      return true
    of "whatsapp":
      rig.whatsappTurn = turn
      if not whatsappStarter(rig.whatsapp, rig.env(), rig.whatsappTurn,
          rig.hooks.whatsappHttp, rig.logger)():
        return false
      rig.openWebhook()
      return true
    else:
      return false

proc newGatewayRig*(hooks: GatewayHooks): GatewayRig =
  ## The supervisor `dashboard.py::main` builds: three starters, the
  ## registry's gateway fields, one stop seam — plus the three handles and
  ## the agent turns they answer with. Builds nothing and starts nothing:
  ## `reconcileHook` is the caller (Python reconciles after the port walk,
  ## so a bind failure cannot leave half a dashboard behind).
  result = GatewayRig(hooks: hooks, logger: hooks.loggerOf(),
    telegram: newTelegramLive("telegram"),
    whatsapp: newWhatsappLive("whatsapp"),
    discord: newDiscordLive("discord"),
    discordIdleMs: 0, discordDials: 0, telegramEmptyPolls: 0,
    schedulerAt: 0)
  result.telegramTurn = hooks.respond("telegram")
  result.whatsappTurn = hooks.respond("whatsapp")
  result.discordTurn = hooks.respond("discord")
  result.sup = newSupervisor(
    [("telegram", result.rigStarter("telegram")),
     ("discord", result.rigStarter("discord")),
     ("whatsapp", result.rigStarter("whatsapp"))],
    gatewayEnvFields(), result.stopHook())

proc reconcileHook*(rig: GatewayRig): GatewayHook =
  ## `supervisor.reconcile()` at startup (Python: one call, no keys, so
  ## every known starter). Reports are discarded here on purpose: the panel
  ## reads the handles themselves, and a failed gateway already says so on
  ## its own status line.
  result = proc() {.closure.} =
    var env = rig.env()
    discard rig.sup.reconcile(env, @[], rig.statusSeam())

proc reloadHook*(rig: GatewayRig): GatewayReloadFn =
  ## `_gateway_reloader`: a connections save reconciles the keys it touched
  ## and hands the statuses back, which is where `applyIntegration` turns
  ## a failed start into the save's error and a good one into health.
  result = proc(keys: seq[string]): Table[string, IntegrationStatus] =
    var env = rig.env()
    for key, report in pairs(rig.sup.reconcile(env, keys, rig.statusSeam())):
      result[key] = gatewayReportStatus(report)

proc gatewayStatusFn*(rig: GatewayRig): GatewayStatusFn =
  ## `_gateway_status_provider`: the panel's standing for one key.
  ## `false` is Python's `None` — a key with no handle, which `_status`
  ## then reads as "not proven", so a never-started gateway keeps whatever
  ## the health store says instead of claiming a connection.
  result = proc(key: string): (bool, IntegrationStatus) {.closure.} =
    let (present, report) = supervisorStatus(rig.sup, key, rig.statusSeam())
    if not present:
      return (false, IntegrationStatus())
    (true, gatewayReportStatus(report))

proc shutdownHook*(rig: GatewayRig): GatewayHook =
  ## `supervisor.shutdown()` at exit (`finally:` in Python): stop every
  ## gateway, then leave nothing bound behind.
  result = proc() {.closure.} =
    rig.sup.supervisorShutdown()
    rig.closeWebhook()
    rig.dropGateway()
    rig.closeBrowser()

proc clockOf(rig: GatewayRig): DiscordNowFn =
  ## The injected clock, or wall time — the same default `discordRun` uses,
  ## so the heartbeat cadence and the spend cap are honest in production.
  if rig.hooks.now.isNil:
    result = proc(): float = epochTime()
  else:
    result = rig.hooks.now

proc tickTelegram(rig: GatewayRig): bool =
  ## ONE `getUpdates` cycle between browser requests (Python's poller
  ## thread, one poll). Skipped when the poller is not live: unconfigured,
  ## stopped, or dead on its own token — a handle that reported itself
  ## stopped stays stopped until a `reconcile` restarts it, which is what
  ## PTB's dead poller thread does. Returns whether a TURN ran.
  ##
  ## The counter at the end is the L4 backoff: a poll that ran a turn proves
  ## the bot is not idle, so it starts over at the base cadence; a poll that
  ## found nothing (an empty `result`, a refused stranger, a retryable API
  ## error) is one piece of evidence that this bot has nothing to say. The
  ## window that evidence buys is `telegramIdleWaitMs`, read by the loop.
  if not rig.sup.running.getOrDefault("telegram", false) or
      rig.telegram.stop or not rig.telegram.running:
    return false
  let token = rig.env().getOrDefault("TELEGRAM_BOT_TOKEN", "")
  if token.len == 0:
    return false
  let turns = telegramPoll(rig.telegram, rig.hooks.telegramHttp,
    parseAllowedIds(rig.env().getOrDefault("TELEGRAM_ALLOWED_USER", "")),
    token, rig.telegramTurn, rig.logger, rig.env(),
    gatewayTickPollTimeout)
  if turns > 0:
    rig.telegramEmptyPolls = 0
  else:
    inc rig.telegramEmptyPolls
  result = turns > 0

proc endDiscordSession(rig: GatewayRig) =
  ## A gateway session that ended: the socket goes and the handle stops (so
  ## the panel stops claiming a live bot), then — unless the dial budget is
  ## spent — the handle is re-armed for the next tick's dial. That is the
  ## sequence `discordServe` runs, minus the command's exit.
  ##
  ## The budget counts CONSECUTIVE dials, and a connection that proved
  ## itself (`READY`, a message) resets it: a gateway that worked for an
  ## hour and then dropped must not inherit the debt of the connections
  ## that failed before it.
  discordStopFn(rig.discord)("discord")
  rig.dropGateway()
  if rig.discordDials >= discordDialBudget:
    rig.logger(discordDialBudgetLine)
    rig.discordDials = 0
    return
  if not rig.sup.running.getOrDefault("discord", false):
    return
  discordRearm(rig.discord, rig.env())
  rig.discord.stop = false
  rig.discord.running = true

proc tickDiscord(rig: GatewayRig): bool =
  ## ONE read of the Discord gateway between browser requests.
  ##
  ## Documented choice (the task file asked for it explicitly): the
  ## supervised gateway does NOT call `discordServe`. `discordServe` owns
  ## the socket AND blocks in its reconnect loop for the life of the
  ## process, which is right for `waku discord` and wrong here — a
  ## supervised bot that stops the dashboard from answering its own page is
  ## the one shape this port must not ship. So the dashboard pumps the wire
  ## itself, through the very seams 7d2-1/7d2-2 left open: `DiscordDialFn`
  ## to connect, `receiveDiscordEvent` to read, `discordHandleMessage` to
  ## answer. The step is the switch `discordRun` runs; the loop and the dial
  ## stay in `discord.nim`, which is where a second reader can find them.
  ##
  ## Two policies carried over: a REFUSED dial is reported once and stops
  ## the handle (a connection that never existed must read as stopped, not
  ## as "starting" forever), and a socket quiet for two missed heartbeats
  ## stops the handle too. Returns whether a TURN ran.
  if not rig.sup.running.getOrDefault("discord", false) or rig.discord.stop:
    rig.dropGateway()
    return false
  let token = rig.env().getOrDefault("DISCORD_BOT_TOKEN", "")
  if rig.gateway.isNil:
    inc rig.discordDials
    if rig.discordDials > discordDialBudget:
      rig.logger(discordDialBudgetLine)
      rig.discordDials = 0
      rig.discord.stop = true
      rig.discord.running = false
      rig.discord.ready = false
      closeRunner(rig.discord.runner)
      return false
    let (ok, wire, why) = rig.hooks.discordDial(token)
    if not ok:
      rig.logger(why)
      rig.discord.stop = true
      rig.discord.running = false
      rig.discord.ready = false
      closeRunner(rig.discord.runner)
      return false
    rig.gateway = wire
    rig.discord.running = true
    rig.discordIdleMs = 0
  let clock = rig.clockOf()
  let env = rig.env()
  let event = receiveDiscordEvent(rig.discord, rig.gateway,
    discordTickTimeoutMs)
  # Anything that came off the socket is activity for the OTHER gateways'
  # backoff too (a message, a hello, a heartbeat this loop answers): the
  # telegram counter counts "this bot is idle", and a live Discord
  # conversation is proof it is not. Only `deTimeout` — the transport said
  # nothing at all in the window — leaves it alone.
  if event.kind != deTimeout:
    rig.telegramEmptyPolls = 0
  case event.kind
  of deTimeout:
    rig.discordIdleMs += discordTickTimeoutMs
    # `discordRun` counts idle TICKS at the heartbeat interval; a tick here
    # is milliseconds, so the honest question is "two heartbeats with
    # nothing at all", which is what a dropped socket looks like.
    if rig.discord.heartbeatMs > 0 and
        rig.discordIdleMs > 2 * rig.discord.heartbeatMs:
      rig.logger(discordQuietLine)
      rig.endDiscordSession()
  of deHello:
    rig.discordIdleMs = 0
    discard discordSendJson(rig.gateway,
      discordIdentify(token, rig.discord.intents))
    rig.discord.lastHeartbeat = clock()
    discard discordSendJson(rig.gateway, discordHeartbeat(rig.discord.seq))
  of deHeartbeat:
    rig.discordIdleMs = 0
    rig.discord.lastHeartbeat = clock()
    discard discordSendJson(rig.gateway, discordHeartbeat(rig.discord.seq))
  of deReady, deAck:
    rig.discordIdleMs = 0
    rig.discordDials = 0     # this connection works: the budget is fresh
  of deStopped, deNone:
    rig.discordIdleMs = 0
  of deMessage:
    rig.discordIdleMs = 0
    rig.discordDials = 0
    result = discordHandleMessage(rig.discord, event.message,
      rig.hooks.discordHttp, token,
      parseDiscordIds(env.getOrDefault("DISCORD_ALLOWED_USER", "")),
      parseDiscordIds(env.getOrDefault("DISCORD_ALLOWED_CHANNEL", "")),
      parseRequireMention(env.getOrDefault("DISCORD_REQUIRE_MENTION", "1")),
      rig.discordTurn, rig.logger, clock(), env)
  of deReconnect:
    rig.logger(discordReconnectLine)
    rig.endDiscordSession()
  of deInvalidSession:
    rig.logger(discordReconnectLine & "session invalid (" & event.detail & ")")
    rig.endDiscordSession()
  of deClosed:
    rig.logger(discordSocketClosedLine & event.detail)
    rig.endDiscordSession()

proc gatewayTick*(rig: GatewayRig): bool =
  ## What one pass of the loop does for the gateways Python ran on threads:
  ## the telegram poll, then one step of the Discord gateway. Returns
  ## whether anything was ANSWERED (a turn ran) — the loop uses it to skip
  ## its idle wait, so a burst of messages is drained back-to-back.
  result = tickTelegram(rig) or tickDiscord(rig)

proc telegramIdleWaitMs*(emptyPolls: int): int =
  ## The window an idle pass pays after `emptyPolls` consecutive empty
  ## telegram polls: `dashboardIdleWaitMs` until the bot has said nothing
  ## once, then that wait times `telegramBackoffFactor` per further empty
  ## poll, never more than `telegramBackoffMaxMs`.
  ##
  ## Both ends of the rule live here on purpose. `tickTelegram` maintains
  ## the counter and `multiplexStep` reads the window through this function,
  ## so the cadence is one exported value a test pins, not arithmetic
  ## sprinkled through the loop. The first empty poll keeps the old cadence
  ## because a burst arrives one update at a time: the first silence is not
  ## yet idleness.
  ##
  ## The early return is the overflow guard too. The wait doubles at most
  ## until the cap, so a rig left idle for a week cannot walk an `int` off
  ## the end.
  result = dashboardIdleWaitMs
  if emptyPolls <= 1:
    return
  var ms = dashboardIdleWaitMs
  for _ in 1 ..< emptyPolls:
    if ms >= telegramBackoffMaxMs:
      return telegramBackoffMaxMs
    ms = ms * telegramBackoffFactor
  result = min(ms, telegramBackoffMaxMs)

proc idleWaitMs*(rig: GatewayRig): int =
  ## The window THIS pass's wait pays, read from the rig as it is now — the
  ## same live read `liveSeams` documents for the webhook listener, because
  ## the counter moves while the loop is running and the wait must not be
  ## the window a pass started with.
  telegramIdleWaitMs(rig.telegramEmptyPolls)

# ── the one loop ──────────────────────────────────────────────────────

type
  LoopStepFn* = proc(srv: var DashboardServer): bool {.closure.}
    ## "Serve whatever is waiting on this channel, if anything": `true`
    ## means a request was served. The browser channel takes one connection
    ## and answers it through `serveOne`; the webhook channel takes one and
    ## answers it through whatsapp's door. Both take it through a
    ## `TakeConn`, which is what keeps this loop testable with no socket.
  MultiplexSeams* = object
    ## The three halves of the loop, injected so `multiplexPass` is
    ## pinnable offline: nil means "nothing on this channel", which is what
    ## a dashboard with no webhook and no browser request looks like.
    browser*: LoopStepFn
    webhook*: LoopStepFn
    wait*: proc(timeoutMs: int) {.closure.}
      ## What a pass that found nothing pays before looking again, with the
      ## window it has to pay AS an argument: the loop decides how long (the
      ## idle telegram backoff) and the seam only waits. That split is what
      ## keeps the cadence injectable — a test records the windows instead of
      ## sleeping through them — and it is why the production half is still
      ## `waitForListener` over the two real listeners.

proc takeConn*(listener: Socket): TakeConn =
  ## The dashboard's `TakeConn`: a select-based take, so "nothing waiting
  ## right now" is an answer instead of a park. This is the seam
  ## `serveWhatsapp` documents as "the dashboard injects a select-based
  ## take" — `selectRead` over the listener's descriptor answers in zero
  ## milliseconds and leaves the loop's own wait to bound the idle case.
  result = proc(): (bool, Socket) {.closure.} =
    if listener.isNil:
      return (false, nil)
    var handles: seq[SocketHandle] = @[listener.getFd()]
    if selectRead(handles, 0) == 0:
      return (false, nil)
    var client: Socket
    try:
      listener.accept(client)
    except OSError:
      return (false, nil)   # a client that hung up between the two
    return (true, client)

proc serveWebhookRequest*(rig: GatewayRig, client: Socket) =
  ## ONE Meta webhook request, answered through whatsapp's own door —
  ## verification, signature, the 200-before-the-turn order and the turn
  ## policy all stay in `whatsapp.nim`. A verb that does not parse answers
  ## 404, the shape `serveWhatsapp` itself uses.
  ##
  ## Documented choice: this half of the loop calls `serveWhatsappRequest`,
  ## not `serveWhatsapp`. `serveWhatsapp` is the standalone command's
  ## blocking accept loop — it prints its banner, owns `running` from bind
  ## to exit and only returns when the handle is stopped, so a supervisor
  ## re-entering it per pass would re-print the banner every pass and leave
  ## the panel reading "stopped" between requests. `TakeConn` is still the
  ## seam connections arrive through, so the wire contract stays one thing.
  let req = readWhatsappRequest(client)
  if req.verb.len == 0:
    writeWhatsappResponse(client, 404, "{}")
    return
  let env = rig.env()
  proc write(status: int, body: string) =
    writeWhatsappResponse(client, status, body)
  discard serveWhatsappRequest(req,
    env.getOrDefault("WHATSAPP_VERIFY_TOKEN", ""),
    env.getOrDefault("WHATSAPP_APP_SECRET", ""),
    env.getOrDefault("WHATSAPP_ALLOWED_PHONE", ""),
    env.getOrDefault("WHATSAPP_TOKEN", ""),
    env.getOrDefault("WHATSAPP_PHONE_NUMBER_ID", ""),
    rig.hooks.whatsappHttp, rig.whatsappTurn, rig.logger, env,
    live = rig.whatsapp, write = write)

proc browserStep*(listener: Socket): LoopStepFn =
  ## The browser channel: one accepted connection through `serveOne`,
  ## closed exactly like `defaultServe` closes it (including the swallow —
  ## one bad request must not take the loop down). A WebSocket upgrade
  ## is kept, not closed: `serveOne` registers it in `srv.wsClients`
  ## and returns true, and `multiplexPass` ticks that list once per
  ## pass, so the live `waku dashboard` loop pushes live state the
  ## same way `defaultServe` does.
  let take = takeConn(listener)
  result = proc(srv: var DashboardServer): bool {.closure.} =
    let (got, client) = take()
    if not got:
      return false
    var keep = false
    try:
      keep = serveOne(srv, client, allowWs = true)
    except CatchableError:
      discard
    if not keep:
      try:
        client.close()
      except CatchableError:
        discard
    return true

proc webhookStep*(rig: GatewayRig): LoopStepFn =
  ## The webhook channel: one accepted connection through whatsapp's door,
  ## skipped entirely while no webhook is bound (the row is off).
  result = proc(srv: var DashboardServer): bool {.closure.} =
    if rig.webhook.isNil:
      return false
    let (got, client) = takeConn(rig.webhook)()
    if not got:
      return false
    try:
      rig.serveWebhookRequest(client)
    except CatchableError:
      discard   # a client that hung up mid-request: serve the next one
    try:
      client.close()
    except CatchableError:
      discard
    return true

proc waitForListener*(listeners: seq[Socket],
                      timeoutMs = dashboardIdleWaitMs) =
  ## Block until one of `listeners` has a connection waiting or the window
  ## closes — the bounded wait an idle pass pays, and the one place this
  ## loop blocks at all. `selectRead` prunes the list down to the ready
  ## descriptors, which is exactly the question ("is anyone there?") the
  ## loop asks after a pass found nothing. An empty list sleeps the window:
  ## with no listener bound there is nothing to watch.
  ##
  ## The window grows while an idle bot backs off (`telegramIdleWaitMs`), and
  ## that costs a browser request nothing: the select returns the moment a
  ## descriptor is ready, so the window bounds how often Telegram is asked,
  ## never how long a person waits for their page.
  var handles: seq[SocketHandle] = @[]
  for listener in listeners:
    if not listener.isNil:
      handles.add(listener.getFd())
  if handles.len == 0:
    sleep(timeoutMs)
    return
  discard selectRead(handles, timeoutMs)

proc liveSeams*(srv: var DashboardServer, rig: GatewayRig): MultiplexSeams =
  ## The process's three halves: bind the browser listener (the port walk
  ## already chose a free port, like `defaultServe`), take webhook requests
  ## off the rig's own listener, and wait on both when a pass found
  ## nothing. The wait reads the rig as it is NOW, because a connections
  ## save can bind the webhook listener long after this ran.
  var listener = newSocket()
  listener.setSockOpt(OptReuseAddr, true)
  listener.bindAddr(Port(srv.port), srv.host)
  listener.listen()
  rig.browser = listener
  result = MultiplexSeams(
    browser: browserStep(listener),
    webhook: webhookStep(rig),
    wait: proc(timeoutMs: int) {.closure.} =
      waitForListener(@[listener, rig.webhook], timeoutMs))

proc multiplexPass*(srv: var DashboardServer, rig: GatewayRig,
                     seams: MultiplexSeams): bool =
  ## ONE pass of the loop, in the order the port cares about: the browser
  ## first (a person waiting on the page is served before a gateway asks
  ## its own network), then the webhook, then the gateways. Returns whether
  ## the pass found anything to do.
  ##
  ## A webhook request clears the telegram backoff BEFORE the gateways are
  ## asked, because a message arriving on the webhook is the clearest proof
  ## there is that this person is talking to the bot right now — the empty
  ## poll that follows in the same pass is then the first of a new count.
  result = false
  if not seams.browser.isNil and seams.browser(srv):
    result = true
  if not seams.webhook.isNil and seams.webhook(srv):
    result = true
    rig.telegramEmptyPolls = 0
  if rig.gatewayTick():
    result = true
  # The push clients ride the pass like the gateways do: once per
  # pass, after everything that could have produced a trace event.
  # A tick with no clients registered is a no-op, and the reply
  # cadence is bounded by the idle wait between passes.
  wsTick(srv, nowMonoMs())

proc experimentalOn(env: Table[string, string]): bool =
  ## The experimental switch as the loop reads it. `applySettings` writes
  ## this key into `srv.deps.env` — the same live table the gateway rig
  ## reads — so a save in the panel is the next pass's answer, and the
  ## three spellings are the ones `loadSettings` accepts.
  env.getOrDefault("WAKU_EXPERIMENTAL", "") in ["1", "true", "yes"]

proc schedulerTick(srv: DashboardServer, rig: GatewayRig) =
  ## C2b: the dashboard's half of the ticker. Off, this costs one table
  ## lookup and touches nothing else — no store, no clock, no spawn. On,
  ## it is at most one tick a second, and every line the gate answers (a
  ## fired brief's reply, or the tick's own failure) goes to the log
  ## mirror `you › …` already uses. A store that will not open is one
  ## more log line: this hook must never be why the loop stops.
  let experimental = experimentalOn(srv.deps.env)
  if srv.deps.home.len == 0 or not experimental:
    return
  let now = getTime().toUnix()
  if now <= rig.schedulerAt:
    return
  rig.schedulerAt = now
  var db: DbConn
  try:
    db = connectDb(srv.deps.home)
    for line in tickIfDue(db, experimental, now):
      rig.logger("scheduler · " & line)
  except CatchableError as exc:
    rig.logger("scheduler · tick failed: " & exc.msg)
  finally:
    closeDbQuietly(db)

proc multiplexStep*(srv: var DashboardServer, rig: GatewayRig,
                    seams: MultiplexSeams): bool =
  ## One iteration of `multiplexServe`, including the wait rule: a pass that
  ## found something goes straight round again (a burst of requests or of
  ## queued messages is drained back-to-back), and a pass that found
  ## nothing pays the bounded wait — which is `idleWaitMs`, so the poll
  ## cadence backs off while nothing is happening and returns to the base
  ## cadence the moment something does. Returns whether the pass did
  ## anything — the loop ignores it, a test reads it.
  ##
  ## C2b: the idle half is where a due brief runs, never ahead of a
  ## request that is already waiting. A fired brief blocks this pass while
  ## its worker runs, the same posture `multiplexServe` already accepts for
  ## a gateway turn; the tick is wrapped by `schedulerTick`, so a broken
  ## store or a raising spawn is a log line and the next pass runs.
  if multiplexPass(srv, rig, seams):
    return true
  srv.schedulerTick(rig)
  if not seams.wait.isNil:
    seams.wait(rig.idleWaitMs())
  return false

proc multiplexServe*(srv: var DashboardServer, rig: GatewayRig,
                     seams: MultiplexSeams) =
  ## The accept loop that stands in for Python's `serve_forever()` plus
  ## its three gateway threads. One pass at a time, one thread, no
  ## scheduler: a gateway TURN still blocks the loop while it runs, which
  ## is the posture 8b already accepted for streaming chat turns.
  while true:
    discard multiplexStep(srv, rig, seams)

proc serveFn*(rig: GatewayRig): ServeFn =
  ## The `ServeFn` `runDashboardCmd` is handed: the one loop, with the
  ## process's real sockets bound here and nowhere else.
  result = proc(srv: var DashboardServer) {.closure.} =
    multiplexServe(srv, rig, liveSeams(srv, rig))

proc gatewayAgents*(providers: seq[Provider], settings: Settings,
    dotenvPath: string,
    envOf: proc(): Table[string, string] {.closure.}): GatewayRespondFn =
  ## One agent per supervised gateway, built on its first turn: Python's
  ## `GatewayAgentRunner(_build_agent, session_id=key)` pair, where the
  ## build happens inside the runner's first turn too. Each box owns its own
  ## conversation thread named after the gateway, and Discord gets its own
  ## memory home from `DISCORD_HOME` (the same override
  ## `waku.discord`'s dispatch passes). A build failure raises inside the
  ## turn, where `runGatewayTurn` records it as `message handling` and the
  ## partner gets the shared error reply.
  ##
  ## The key and the home are read through `envOf` when the box is BUILT, so
  ## a key saved in the panel is the key the next gateway turn uses — the
  ## same "the process env is what the gateway reads" shape Python has.
  ##
  ## A call is a START: it builds that gateway's own box, and a restart
  ## builds a fresh one, exactly like Python's `start_in_background` making a
  ## new `GatewayAgentRunner` (new agent, new session thread) every time.
  ## Nothing is cached here — the box lives exactly as long as the turn
  ## closure the supervisor holds.
  result = proc(source: string): RespondFn {.closure.} =
    var s = settings
    let env = envOf()
    if source == "discord":
      let home = env.getOrDefault("DISCORD_HOME", "")
      if home.len > 0:
        s.home = home
    let box = WakuBox(providers: providers, dotenvPath: dotenvPath,
      settings: s, sessionId: source,
      apiKey: env.getOrDefault("WAKU_API_KEY", ""))
    result = proc(text: string): string {.closure.} =
      box.ensureWaku()
      if box.buildError.len > 0:
        raise newException(CatchableError, box.buildError)
      box.waku.graphTurn = bindTriageTurn(box.waku)
      box.waku.respond(text, cli.liveObserver, source, false).reply

proc liveGatewayHooks*(providers: seq[Provider], settings: Settings,
    dotenvPath: string,
    envOf: proc(): Table[string, string] {.closure.}): GatewayHooks =
  ## The process's seams: the real Bot API, Graph API and Discord REST
  ## clients, the real gateway dial, stdout as the terminal mirror, and one
  ## lazy agent per gateway. Only here does a gateway touch the network.
  result = GatewayHooks(
    envOf: envOf,
    logger: nil,   # plain stdout, the default `loggerOf` resolves
    respond: gatewayAgents(providers, settings, dotenvPath, envOf),
    telegramHttp: liveTelegramHttp,
    whatsappHttp: liveWhatsappPost,
    discordHttp: liveDiscordPost,
    discordDial: liveDiscordWire,
    now: nil,      # wall time, the default `clockOf` resolves
    webhookHost: "0.0.0.0",
    webhookPort: whatsappPort)

proc checkDashboardCmd*(providers: seq[Provider], settings: Settings,
                        dotenvPath: string): int =
  ## In-process dashboard entry: build live deps and walk the port with
  ## a free-probe, without touching sockets or serving. Lets `runCommand`
  ## stay embeddable (and the 4e dispatch test green) while the binary
  ## serves for real below.
  try:
    var deps = buildDashboardDeps(providers, settings, dotenvPath)
    discard prepareDashboard(deps, proc(port: int): bool = false)
    return 0
  except CatchableError as exc:
    stderr.writeLine(exc.msg)
    return 1

proc serveDashboardCmd*(providers: seq[Provider], settings: Settings,
                        dotenvPath: string): int =
  ## Process dashboard entry: build, walk past busy ports for real,
  ## print the URL, reconcile the gateways, serve the ONE loop (browser +
  ## webhook + the two polled gateways), shut the gateways down.
  ##
  ## 7d2-3 owns the wiring, and it lives HERE rather than in
  ## `buildDashboardDeps` on purpose: `DashboardDeps` is a flat object
  ## literal every constructor and test fills positionally, so the seams
  ## this unit needs (a supervisor bound to a live env, a serve loop that
  ## pumps it) belong to the process entry, not to the handler bundle. The
  ## in-process `checkDashboardCmd` above therefore validates a dashboard
  ## with no gateway running, exactly like Python's embedders.
  try:
    var deps = buildDashboardDeps(providers, settings, dotenvPath)
    var srv = prepareDashboard(deps)
    # The rig reads the env the panel writes: `srv.deps` is reached through
    # a `var` local (the nested proc captures it by reference), so a save
    # from the connections panel is the next `reconcile`'s input. Building
    # this after `prepareDashboard` is what makes it the SERVER's table
    # rather than the local one the server was copied from — see
    # `GatewayHooks.envOf` for why that distinction is load-bearing.
    proc envLive(): Table[string, string] = srv.deps.env
    # The browser seams were bound to the pre-server box in
    # `buildDashboardDeps`; rebind them against the server's live env
    # table so a Connections save applies to the next browser turn
    # (chat seams rebuild their triage binder per turn), exactly like
    # it does to the next gateway turn.
    if not srv.deps.box.isNil:
      srv.deps.chatFn = liveChatFn(srv.deps.box, envLive)
      srv.deps.chatStreamFn = liveChatStreamFn(srv.deps.box)
      srv.deps.voiceFn = liveVoiceFn(envLive)
    let rig = newGatewayRig(
      liveGatewayHooks(providers, settings, dotenvPath, envLive))
    srv.deps.gatewayStatus = rig.gatewayStatusFn()
    srv.deps.gatewayReload = rig.reloadHook()
    var arenaEnv = initTable[string, string]()
    for k, v in envPairs():
      arenaEnv[k] = v
    let adeps = ArenaDeps(home: settings.home, providers: providers,
      dotenvPath: dotenvPath, apiKey: getEnv("WAKU_API_KEY"),
      fetch: liveSearchFetch, gh: liveGhRun,
      apple: liveAppleSeams(),
      makeExchange: liveStdioFactory(), httpPost: liveHttpPostFn(),
      env: arenaEnv, buildClient: nil, browseFetch: liveBrowseFetch,
      jevPost: liveJevPost, jevKey: getEnv("TYPESAFE_API_KEY"),
      nowUnix: getTime().toUnix())
    srv.deps.raceFn = makeLiveRace(adeps)
    srv.deps.judgeFn = makeLiveJudge(adeps)
    srv.deps.turnJudgeFn = makeLiveTurnJudge(adeps, settings.provider)
    # `srv.deps.skillGraphDraftFn` is already live: `buildDashboardDeps`
    # wired it from the configured provider, because a draft needs nothing
    # but the model call this block's box gives a race (spec S14d).
    srv.deps.memoryRunFn = makeLiveMemoryRun(adeps)
    srv.deps.judgmentRaceFn = makeLiveJudgmentRace(adeps)
    return runDashboardCmd(srv, rig.reconcileHook(), rig.shutdownHook(),
      rig.serveFn())
  except CatchableError as exc:
    stderr.writeLine(exc.msg)
    return 1
