## Live wiring: the lazy browser agent behind the chat/session
## seams (`ensureWaku`, `bindTriageTurn`, the live `*Fn` seams,
## `buildDashboardDeps`), the slash commands and probes, plus the
## process entries that bind them to the gateway rig
## (`gatewayAgents`, `liveGatewayHooks`, `checkDashboardCmd`,
## `serveDashboardCmd`). Moved verbatim out of `dashboard.nim`
## (module-split slice 4, T9); `dashboard.nim` imports and
## re-exports this module so `import dashboard` keeps every name
## it had.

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

import ../app
import ../apple
import ../arena
import ../arena_live
import ../catalog
import ../cli
import ../client
import ../commands
import ../aggregate
import ../connect
import ../config
import ../db
import ../delegate
import ../workers
import ../discord
import ../experimental
import ../gather
import ../gateway
import ../github
import ../gitlab
import ../http
import ../integrations
import ../observe
import ../mcp
import ../judgment_cases
import ../memory_arena
import ../memory_live
import ../providers
import ../registry
from ../graph/registry import enabledWorkflows, defaultPlugins, parsePluginList,
  pluginGraph, pluginGraphNames, registerPluginGraph, workflowNames
from ../graph/inventory import inventoryEntries, SkillStatus
import ../graph/hostfns
import ../graph/plugins
from ../graph/engine import runGraph, describe
import ../search
import ../rungraph
import ../session
import ../supervisor
import ../skills except FetchFn
import ../telegram
import ../tools
from ../trace import compose, tracerEvent
import ../triage
import ../voiceio
import ../whatsapp
import ../wire
import ./deps
import ./actions
import ./status
import ./server
import ./gateway as dashGateway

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
      runGraph = runGraph, capabilityClient = client,
      capabilityModel = s.model,
      capabilityObserver = box.waku.tracer.tracerEvent())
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
  ## The catalog `FetchFn` with a live client: a GET with a 15s
  ## timeout. 4xx/5xx raises carrying the status line, like the
  ## transport (`getContent`) before it — `listModels` turns it
  ## into the listed=false shape, never a 500. The client comes
  ## from `http.nim`'s one helper, so a catalog URL gets the TLS
  ## context in a `-d:wakuTls` build.
  ##
  ## NETBOUNDS (OCR follow-ups slice B/F2b): over
  ## `cappedFetchFollow` — scheme validated before the Bearer
  ## header is built and before every redirect hop; provider
  ## models endpoints are followed (max 5, per-hop re-validated,
  ## body capped per hop) exactly as the stdlib client followed
  ## them, with `Authorization` stripped on a cross-origin hop.
  ## The client closes in `cappedFetch`'s bare finally per hop.
  requireHttpScheme(url)
  let headers = if key.len > 0:
      newHttpHeaders({"Authorization": "Bearer " & key})
    else:
      newHttpHeaders()
  let r = cappedFetchFollow(url, "GET", "", headers,
    timeoutMs = 15000, maxRedirects = 5)
  if r.status in 400 .. 599:
    raise newException(HttpRequestError, r.statusLine)
  if r.truncated:
    raise newException(ValueError,
      "response body exceeds the " & $httpBodyCap & " byte cap")
  result = r.text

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

proc gatewayAgents*(providers: seq[Provider], settings: Settings,
    dotenvPath: string,
    envOf: proc(): Table[string, string] {.closure.}): dashGateway.GatewayRespondFn =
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
    envOf: proc(): Table[string, string] {.closure.}): dashGateway.GatewayHooks =
  ## The process's seams: the real Bot API, Graph API and Discord REST
  ## clients, the real gateway dial, stdout as the terminal mirror, and one
  ## lazy agent per gateway. Only here does a gateway touch the network.
  result = dashGateway.GatewayHooks(
    envOf: envOf,
    logger: nil,   # plain stdout, the default `dashGateway.loggerOf` resolves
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
    # `dashGateway.GatewayHooks.envOf` for why that distinction is load-bearing.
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
    let rig = dashGateway.newGatewayRig(
      liveGatewayHooks(providers, settings, dotenvPath, envLive))
    srv.deps.gatewayStatus = dashGateway.gatewayStatusFn(rig)
    srv.deps.gatewayReload = dashGateway.reloadHook(rig)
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
    return runDashboardCmd(srv, dashGateway.reconcileHook(rig),
      dashGateway.shutdownHook(rig), dashGateway.serveFn(rig))
  except CatchableError as exc:
    stderr.writeLine(exc.msg)
    return 1
