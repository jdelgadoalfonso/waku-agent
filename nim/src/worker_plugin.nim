## Worker plugin — T2: a graph plugin as a headless worker turn.
##
## Pure turn logic for `waku --role worker --agent plugin:<name>`. The
## live entrypoint (`.so` load, local host scope, `runGraph`, stdout
## write) stays in `waku.nim` so this module and its tests stay
## offline: inject `PluginFn`, get back the exact child lines to emit.
##
## - valid task -> `event` (turn ready), one sanitized `event` per
##   graph step and tool event the run recorded (T3), a `cost` line
##   when the run reported token counts, any log lines, then `done`
##   (reply plus an empty `draft_path`: the worker writes nothing,
##   the parent files)
## - invalid task or run raising -> `error`, never raises; a run that
##   raised mid-graph still emits the steps and tools it recorded,
##   then its cost when it spent, before the error (T3, pinned)
##
## No usage in the state means no model call happened: no invented
## charge — the same rule as slice 10. Only manifests the eligibility
## gate (`pluginWorkerEligible`) accepts ever reach this runner.

import std/json
import std/os
import std/strutils

import ./config  # Settings (S16 self_inventory binding)
import ./delegation
import ./github
import ./gitlab
import ./gmail
import ./google_auth
import ./graph/engine
import ./graph/hostfns
import ./graph/plugins
import ./loop
import ./search
import ./skills  # bundledSkillDirs (S16 default)
import ./tools  # Tool (S16 MCP-presence list)
import ./wire
import ./worker_gather
import ./workertools

type
  PluginFailed* = object of CatchableError
    usage*: JsonNode
      ## The partial spend of a run that raised after an llm call.
    steps*: JsonNode
      ## The sanitized node steps recorded before the raise (T3):
      ## `{node, ms, error}` entries, nil when no step finished.
    toolEvents*: JsonNode
      ## The sanitized tool events recorded before the raise (T3):
      ## `{tool, duration_ms, ok}` entries, nil when none happened.

  PluginFn* = proc(): JsonNode {.closure.}
    ## Run one plugin turn and return its final state (`reply`,
    ## `draft_path`, and — like slice 10 — `usage` when an `llm` node
    ## reported token counts). Tests inject recordings; live code
    ## passes a closure over the manifest graph run. T3: the state may
    ## also carry `steps` and `tool_events` (sanitized by the pure
    ## runner whatever they claim before they become child lines).

proc runPluginWorker*(agent: string, task: JsonNode,
    run: PluginFn): seq[JsonNode] =
  ## One headless plugin turn. `agent` names the worker
  ## (`plugin:<name>`); `pid` is 0 (the parent stamps the observed pid
  ## on receipt).
  var err = ""
  if not parseTaskLine(task, err):
    return @[makeChildLine("error", "", "", agent, 0,
      %*{"message": "invalid task: " & err})]
  let traceId = task.jget("trace_id").getStr()
  let turnId = task.jget("turn_id").getStr()
  var state: JsonNode
  try:
    state = run()
  except PluginFailed as pf:
    # S23: a run that spent tokens then raised still books what it spent.
    # The usage field is nil unless the raiser assigns it: guard it, or the
    # nil dereference escapes this never-raises proc as a Defect.
    # T3, pinned: the steps and tools recorded before the raise ride
    # ahead of the cost and the error, so a crashed run still shows
    # where it spent its time. A bare failure (no fields set) keeps
    # today's one error line exactly.
    result = stepChildLines(pf.steps, agent, traceId, turnId)
    result &= toolChildLines(pf.toolEvents, agent, traceId, turnId)
    if not pf.usage.isNil and pf.usage.kind == JObject:
      result.add(makeChildLine("cost", traceId, turnId, agent, 0, pf.usage))
    result.add(makeChildLine("error", traceId, turnId, agent, 0,
      %*{"message": "plugin failed: " & pf.msg}))
    return result
  except CatchableError as exc:
    return @[makeChildLine("error", traceId, turnId, agent, 0,
      %*{"message": "plugin failed: " & exc.msg})]
  let reply = state.jget("reply").getStr()
  if reply.strip().len == 0:
    # An empty reply would read as success: say so instead, and the
    # parent fails open on the missing claim like any error line.
    # S23: an empty reply that still reports usage books it.
    # T3: its recorded steps and tools ride ahead of that booking.
    result = stepChildLines(state.jget("steps"), agent, traceId, turnId)
    result &= toolChildLines(state.jget("tool_events"), agent, traceId,
      turnId)
    let usage = state.jget("usage")
    if usage.kind == JObject:
      result.add(makeChildLine("cost", traceId, turnId, agent, 0,
        copy(usage)))
    result.add(makeChildLine("error", traceId, turnId, agent, 0,
      %*{"message": "plugin answered nothing"}))
    return result
  let draft = state.jget("draft_path").getStr()
  result = @[
    makeChildLine("event", traceId, turnId, agent, 0,
      %*{"kind": "node_end", "node": agent,
          "reply_len": reply.len}),
  ]
  # T3: one sanitized line per recorded step and tool event, in
  # order, before the cost line — absent keys keep today's sequence.
  result &= stepChildLines(state.jget("steps"), agent, traceId, turnId)
  result &= toolChildLines(state.jget("tool_events"), agent, traceId,
    turnId)
  let usage = state.jget("usage")
  if usage.kind == JObject:
    var payload = copy(usage)
    result.add(makeChildLine("cost", traceId, turnId, agent, 0,
      payload))
  let logs = state.jget("logs")
  if logs.kind == JArray:
    for entry in items(logs):
      result.add(makeChildLine("message", traceId, turnId, agent, 0,
        %*{"kind": "log",
            "level": entry.jget("level").getStr("info"),
            "text": entry.jget("message").getStr()}))
  result.add(makeChildLine("done", traceId, turnId, agent, 0,
    %*{"reply": reply, "draft_path": draft}))

proc pluginRunHeadlessInner(home, pluginName, message, model,
    memoryText: string, client: LlmClient,
    gmailEnabled: bool = false,
    searchFetch: SearchFetchFn = liveSearchFetch,
    gmailFetch: GmailHttpFn = liveGmailFetch,
    gmailNow: GmailClockFn = liveGmailNow,
    settings: Settings = Settings(),
    mcpTools: seq[Tool] = @[],
    bundled: seq[string] = bundledSkillDirs(),
    googleFetch: GoogleHttpFn = liveGoogleFetch,
    googleNow: GoogleClockFn = nil,
    ghEnabled: bool = false,
    ghRun: GhRunner = liveGhRun,
    ghRepo: string = "",
    gitlabGet: GitlabGetFn = liveGitlabGet,
    browseFetch: BrowseFetchFn = liveBrowseFetch): JsonNode =
  ## One headless plugin turn (T2): load the plugin from the worker
  ## home, refuse ineligible manifests, run the manifest graph with a
  ## local host scope, and answer the final state. Raises on load
  ## failure, ineligibility, or a dead run — the caller maps every
  ## raise to one `error` child line, so the parent fails open.
  ##
  ## The local scope serves `llm` with the worker's own client (the
  ## task's effective model is the scope default), reads the run's
  ## own snapshot for `stateKeys`, and answers `plugin_log` on the
  ## run observer.
  ##
  ## worker-live-tools T3: `tool`/`fetch` manifests are eligible
  ## (Log L5) and the scope binds the read-only worker subset
  ## (`buildWorkerTools`: search/fetch, plus the gmail read pair
  ## when `gmailEnabled` — the caller's `settings.gmail`, threaded
  ## by `pluginTaskRunner` from the entrypoint that loaded
  ## settings; the default false is the safe gate for callers that
  ## load none). S16: `settings`/`mcpTools`/`bundled` ride through
  ## to that same binding for `self_inventory` — the caller's
  ## loaded settings and bundled dirs, and the caller's MCP list
  ## (parent-side presence, plus S19's filtered callable
  ## `engram_mem_search` when supplied — connected by the caller,
  ## never here); the defaults are the safe gates for callers
  ## that load none. The per-node `allowed`
  ## check in hostfns still refuses a call the node did not declare,
  ## and the subset —
  ## never the parent's full registry — is what an eligible call
  ## executes against. The in-process graph path (`run_graph`)
  ## keeps its full registry; this binds only the worker scope.
  ##
  ## T3: the collect also records the engine's `node_end` steps
  ## (sanitized {node, ms, error}) and any `tool` event (sanitized
  ## {tool, duration_ms, ok}) into the returned state — and onto a
  ## `PluginFailed` when the run raises after recording some, so the
  ## pure runner can emit them ahead of the error line. Since the
  ## widening, hostfns itself emits those tool events (timed, from
  ## the executed call) on this same observer.
  let path = pluginDir(home) / pluginName & ".so"
  let table = newHostTable(client,
    buildWorkerTools(home, gmailEnabled, searchFetch, gmailFetch,
      gmailNow, settings, mcpTools, bundled, googleFetch, googleNow,
      ghEnabled, ghRun, ghRepo, gitlabGet, browseFetch), model)
  let plugin = loadPlugin(path, addr table[])
  if not pluginWorkerEligible(plugin.nodes):
    raise newException(CatchableError,
      "plugin " & pluginName & " not eligible as worker")
  let handle = nextHostHandle()
  var state = %*{"message": message, "mem_text": memoryText}
  var totalIn, totalOut = 0
  var sawLlm = false
  var logs: seq[JsonNode] = @[]
  var steps: seq[JsonNode] = @[]
  var toolEvents: seq[JsonNode] = @[]
  proc collect(kind: string, ev: JsonNode) {.closure.} =
    if kind == "llm":
      let u = ev.jget("usage")
      if u.kind == JObject:
        totalIn += u.jget("in").getInt(0)
        totalOut += u.jget("out").getInt(0)
      sawLlm = true
    elif kind == "plugin_log":
      logs.add(%*{"level": ev.jget("level").getStr("info"),
                  "message": ev.jget("message").getStr()})
    elif kind == "node_end":
      # T3: the engine's own step timings, sanitized at the door —
      # `keys` and `workflow` never enter the state.
      steps.add(sanitizeNodeStep(ev))
    elif kind == "tool":
      # hostfns emits one sanitized event per executed tool/fetch
      # call (T3 widening); recorded sanitized like every event.
      toolEvents.add(sanitizeToolEvent(ev))
  try:
    discard runGraph(buildPluginGraph(plugin, plugin.nodes, handle),
      state, collect)
  except CatchableError as exc:
    # S23: a run that spent tokens then raised keeps its partial spend.
    # Load/eligibility failures raise before any llm call (no usage).
    # T3: a run that merely finished steps before raising keeps those
    # too — the failure carries whatever the run recorded.
    if sawLlm or steps.len > 0 or toolEvents.len > 0:
      var pf = newException(PluginFailed, "plugin failed: " & exc.msg)
      if sawLlm:
        pf.usage = %*{"kind": "plugin", "model": model,
          "in": totalIn, "out": totalOut}
      if steps.len > 0:
        pf.steps = %steps
      if toolEvents.len > 0:
        pf.toolEvents = %toolEvents
      raise pf
    raise exc
  finally:
    expireHandle(handle)
  var reply = ""
  if state.jget("result").kind == JObject:
    reply = state["result"].jget("reply").getStr()
  elif state.jget("reply").kind == JString:
    reply = state["reply"].getStr()
  result = %*{"reply": reply, "draft_path": ""}
  if sawLlm:
    result["usage"] = %*{"kind": "plugin", "model": model,
      "in": totalIn, "out": totalOut}
  if steps.len > 0:
    result["steps"] = %steps
  if toolEvents.len > 0:
    result["tool_events"] = %toolEvents
  if logs.len > 0:
    result["logs"] = %logs

proc pluginRunHeadless*(home, pluginName, message, model,
    memoryText: string, client: LlmClient,
    gmailEnabled: bool = false,
    searchFetch: SearchFetchFn = liveSearchFetch,
    gmailFetch: GmailHttpFn = liveGmailFetch,
    gmailNow: GmailClockFn = liveGmailNow,
    settings: Settings = Settings(),
    mcpTools: seq[Tool] = @[],
    bundled: seq[string] = bundledSkillDirs(),
    googleFetch: GoogleHttpFn = liveGoogleFetch,
    googleNow: GoogleClockFn = nil,
    ghEnabled: bool = false,
    ghRun: GhRunner = liveGhRun,
    ghRepo: string = "",
    gitlabGet: GitlabGetFn = liveGitlabGet,
    browseFetch: BrowseFetchFn = liveBrowseFetch): JsonNode =
  ## `pluginRunHeadlessInner`, wrapped in a scope save/restore (OCR
  ## GLOBALSCOPE): the inner run installs its worker scope as the
  ## process-global one, so the incumbent scope — the full-registry
  ## scope startup installed for in-process turns — is saved here
  ## and restored in a `finally` covering every exit, load failure
  ## and ineligibility included. Without it, the first in-process
  ## skill turn permanently redirected every later plugin call to
  ## this run's read-only worker subset. In the one-run worker
  ## subprocess the incumbent is nil and the restore is a no-op in
  ## effect.
  let incumbent = activeHostScope()
  try:
    result = pluginRunHeadlessInner(home, pluginName, message, model,
      memoryText, client, gmailEnabled, searchFetch, gmailFetch,
      gmailNow, settings, mcpTools, bundled, googleFetch, googleNow,
      ghEnabled, ghRun, ghRepo, gitlabGet, browseFetch)
  finally:
    installHostScope(incumbent)

proc pluginTaskRunner*(home, pluginName, taskLine, model,
    memoryText: string, client: LlmClient,
    gmailEnabled: bool = false,
    searchFetch: SearchFetchFn = liveSearchFetch,
    gmailFetch: GmailHttpFn = liveGmailFetch,
    gmailNow: GmailClockFn = liveGmailNow,
    settings: Settings = Settings(),
    mcpTools: seq[Tool] = @[],
    bundled: seq[string] = bundledSkillDirs(),
    googleFetch: GoogleHttpFn = liveGoogleFetch,
    googleNow: GoogleClockFn = nil,
    ghEnabled: bool = false,
    ghRun: GhRunner = liveGhRun,
    ghRepo: string = "",
    gitlabGet: GitlabGetFn = liveGitlabGet,
    browseFetch: BrowseFetchFn = liveBrowseFetch): PluginFn =
  ## The `runWorkerCmd` closure as a testable unit: it parses the raw
  ## stdin line, reads the user text from the wire `task` field (not a
  ## `message` key — the triage state key with the same smell), and runs
  ## the plugin headless. An unreadable line raises here, and the caller
  ## maps it to one `error` child line like any failing run.
  ## `gmailEnabled` and the fetch seams ride through to the headless
  ## run unchanged (`runWorkerCmd` passes its loaded
  ## `settings.gmail`; the defaults keep other callers' behaviour
  ## bounded to search/fetch with the live adapters). S16:
  ## `settings`/`mcpTools`/`bundled` ride through the same way for
  ## the `self_inventory` binding — `runWorkerCmd` passes its
  ## loaded settings, its bundled dirs, and the one filtered
  ## `engramSearchTools` spawn (S19, scrubbed env; see there).
  let line = taskLine
  result = proc(): JsonNode {.closure.} =
    let task = parseJson(line.strip())
    pluginRunHeadless(home, pluginName, taskMessage(task), model,
      memoryText, client, gmailEnabled, searchFetch, gmailFetch,
      gmailNow, settings, mcpTools, bundled, googleFetch, googleNow,
      ghEnabled, ghRun, ghRepo, gitlabGet, browseFetch)
