## Productive caller, slices 1-2b: pure helpers, the triage
## `DelegateFn` (offline, no spawn in tests; live code injects
## `defaultWorkerRunner`), and the worker-role side of the same argv.
## Builds the stdin task line, the same-binary argv, and the supervisor
## timeout; maps supervised child lines to the answer and to the trace
## pairs the orchestrator emits on the graph `notify` (which already
## fans out to `Tracer.event`).
##
## T3 adds the graph-builder write-back: the parent's own gate over the
## `v=2` `done` payload (`graphBuilderWriteBack`), the read-only
## capability allowlist it puts on the parcel, and the `no_compile`
## promise S4 keeps in human hands.
##
## T4 adds the phase-1 A2A mapping of that same turn: the parcel travels
## as one JSON-RPC `message/send`, the supervisor still writes the
## request's `params` (the parcel) on stdin, and the supervised turn is
## read back as a `tasks/get` task. `tasks/cancel` is the supervisor's
## kill path, and every non-completed task fails open with the reason.
## No network, no `agent.json`, no SSE: phase 2 owns those.

import std/json
import std/strutils

import ./aggregate
import ./delegation
import ./graph/skillgraph  # validateSkillGraph: the one graph validator
import ./loop
import ./supervisor
import ./trace
import ./triage
import ./wire
import ./worker_graph_builder  # graphBuilderPrefix: the role's one name
import ./workers

const delegateDefaultTimeoutMs* = 30000
  ## Tests and the binder agree on one budget: 30s / 8 tool calls.
const delegateBriefTimeoutMs* = 180_000
  ## The brief loop worker's budget at the default (see
  ## `delegateTimeoutMsFor`): a full loop turn, not a bounded graph run.
const delegateDefaultMaxToolCalls* = 8

const delegateMaxContextChars* = 5000
  ## Bound for the read-only memory snapshot the orchestrator may place
  ## on the task line (T21-D, approved 2026-11-09). The snapshot is
  ## gated retrieval truncated with a `[truncated]` mark, so a turn with
  ## a large store still sends one bounded line.

const delegateWorkers* = @["gather", "brief"]
  ## The agents this binary can actually run headless as a worker. The
  ## gate is offered an agent route only when its worker exists: a route
  ## with nothing behind it would answer every such message with a
  ## fail-open rerun of the local loop. A name here is a real worker: the
  ## N-agent dispatch below (slice T17) needs no new entry, and adding
  ## one without its `--role worker` behaviour would offer a route that
  ## cannot answer. `brief` (T3) is the second entry with a real worker.

proc workerAgents*(candidates: seq[string],
    extra: seq[string] = @[]): seq[string] =
  ## The candidate agents that can actually run, in order and deduped —
  ## what `triageGraphTurn` may offer as an agent route. Built-ins come
  ## from `delegateWorkers`; plugin workers ride `extra`, which the
  ## binder fills from the loaded eligible manifests. Empty keeps the
  ## gate empty: no candidate, no route.
  for agent in candidates:
    if (agent in delegateWorkers or agent in extra) and
        agent notin result:
      result.add(agent)

proc runnableAgents*(entries: seq[JsonNode]): seq[string] =
  ## The installed inventory entries that pass the SAME eligibility gates
  ## the binders already apply, in inventory order: a plugin when
  ## `pluginWorkerNames` accepts its `plugin:<name>` (loaded manifest,
  ## worker-eligible needs), a builtin when `delegateWorkers` holds its
  ## name. The inventory replaces only where the candidate names come
  ## from; the verdict stays where it was, so a name the gate refuses
  ## today is still refused here. Duplicates collapse, first wins.
  for e in entries:
    if not e.jget("installed").getBool():
      continue
    let name = e.jget("name").getStr()
    if name.len == 0 or name in result:
      continue
    if pluginWorkerNames(@[name]).len > 0 or name in delegateWorkers:
      result.add(name)

proc agentRoster*(entries: seq[JsonNode]): seq[string] =
  ## The routes a binder offers and binds: the runnable inventory roster
  ## (`runnableAgents`, already gate-checked) followed by every builtin
  ## worker in `delegateWorkers` the inventory did not list. The fold is
  ## what keeps `brief` offered without any enrollment step: it has a
  ## worker in `delegateWorkers` but no graph topology, so
  ## `inventoryEntries` can never list it, while `gather` normally
  ## arrives through its inventory row and is not repeated. Inventory
  ## order first, then `delegateWorkers` order; duplicates collapse.
  result = runnableAgents(entries)
  for agent in delegateWorkers:
    if agent notin result:
      result.add(agent)

type ContextFn* = proc(message: string): string {.closure.}
  ## Read-only memory for one delegation (T21-D): the orchestrator's
  ## gated retrieval for the task message. Empty means no memory, so
  ## the wire keeps today's empty `context`. Nil keeps today too.

proc truncateContext*(s: string): string =
  ## Bound the memory snapshot (T21-D): short text passes through, long
  ## text keeps the first `delegateMaxContextChars` chars and names the
  ## cut so the worker knows it read a recorte, not the whole store.
  if s.len <= delegateMaxContextChars:
    return s
  result = s[0 ..< delegateMaxContextChars] & "\n[truncated]"

proc workerRole*(args: seq[string]): tuple[isWorker: bool, agent: string] =
  ## Read a command line back: `--role worker` marks a worker process
  ## and `--agent <name>` names it. The same shape `delegateArgv`
  ## builds, arriving inside the child as `commandLineParams` (no binary
  ## at index 0), so the scan never assumes a position. The last
  ## `--role` wins, like any repeated flag.
  var i = 0
  while i < args.len:
    if args[i] == "--role" and i + 1 < args.len:
      result.isWorker = args[i + 1] == "worker"
      i += 2
    elif args[i] == "--agent" and i + 1 < args.len:
      result.agent = args[i + 1]
      i += 2
    else:
      inc i

proc delegateArgv*(binary, agent: string): seq[string] =
  ## Same binary, worker role, named agent. `binary` is the running
  ## executable path; `agent` is e.g. "gather".
  @[binary, "--role", "worker", "--agent", agent]

proc delegateTaskLine*(traceId, turnId, task, context: string,
    timeoutMs = delegateDefaultTimeoutMs,
    maxToolCalls = delegateDefaultMaxToolCalls,
    model = ""): JsonNode =
  ## One stdin line for the worker. Thin over `makeTaskLine` so the
  ## binder has one owner for productive defaults.
  ##
  ## `model` is the child's model override (T19): the parent names the
  ## model it wants this worker to run, and the worker reads the key
  ## back off the line (`worker_gather.taskLineModel`) before its one
  ## model call. The channel is the task line, not the argv, because it
  ## is already the turn's contract: it carries the ids and the budget,
  ## and a second parent never has to remember a flag. Empty (the
  ## default) puts no key on the wire at all, so the line is byte for
  ## byte what it was: an old worker ignores the key, and a new worker
  ## reading an old line reads "inherit the parent's model".
  result = makeTaskLine(traceId, turnId, task, context, timeoutMs,
    maxToolCalls)
  if model.len > 0:
    result["model"] = %model

proc delegateTimeoutSec*(timeoutMs: int): int =
  ## Supervisor seconds that never kill before the child votes
  ## fail-open: ceil(ms/1000) + 1s grace, minimum 1s. 30000ms -> 31s.
  max(1, (timeoutMs + 999) div 1000 + 1)

proc delegateTimeoutMsFor*(agent: string, requestedMs: int): int =
  ## The budget a delegation actually runs under. An explicit caller
  ## budget always wins; at the default, the brief loop worker gets a
  ## turn budget instead of the graph budget: it runs a full loop turn
  ## (observed 12s on the fast path, ~100s slow tail on the free
  ## model) where gather/plugin graphs are bounded node runs that
  ## finish inside 30s. Live 2026-12-10: the uniform default killed
  ## brief mid-turn and the delegation failed open with no child lines.
  if requestedMs != delegateDefaultTimeoutMs:
    return requestedMs
  if agent == "brief":
    return delegateBriefTimeoutMs
  requestedMs

proc delegateReply*(childLines: seq[JsonNode]): string =
  ## The answer is the last `done` payload's reply. Anything else
  ## (events, costs, errors) is trace, not chat — an error-only turn
  ## answers "" and the binder fails open to the local loop.
  for child in childLines:
    if child.kind == JObject and child.jget("type").getStr() == "done":
      let reply = child.jget("payload").jget("reply").getStr()
      if reply.strip().len > 0:
        result = reply

proc delegateDoneLine*(childLines: seq[JsonNode]): JsonNode =
  ## The exact child line `delegateDonePayload` answers from: the last
  ## `done` carrying a non-empty reply in an object payload. Null when
  ## none did. One selection, shared by the payload reader and the
  ## graph-builder identity check (OCR GATE): the line whose agent
  ## and turn ids are vetted is the line whose payload is accepted,
  ## never a different done that happens to share the agent name.
  result = newJNull()
  for child in childLines:
    if child.kind != JObject or child.jget("type").getStr() != "done":
      continue
    let payload = child.jget("payload")
    if payload.kind == JObject and
        payload.jget("reply").getStr().strip().len > 0:
      result = child

proc delegateDonePayload*(childLines: seq[JsonNode]): JsonNode =
  ## The last `done` payload that carried a reply — the very payload
  ## `delegateReply` answered from, so the write-back gate never reads a
  ## different one than the reply came from. `{}` when none did.
  let line = delegateDoneLine(childLines)
  if line.kind == JObject:
    result = line.jget("payload")
  else:
    result = %*{}

proc delegateLoopResult*(childLines: seq[JsonNode]): LoopResult =
  ## One headless worker turn as a `LoopResult`: no tool calls, one
  ## iteration, reply from the last `done`.
  LoopResult(reply: delegateReply(childLines), toolCalls: @[],
    iterations: 1)

proc delegateTracePairs*(
    childLines: seq[JsonNode]): seq[tuple[kind: string, ev: JsonNode]] =
  ## Pure `toTraceEvent` mapping the binder fans out to `Tracer.event`
  ## (and `notify`). Order preserved; caller emits, never rewrites.
  for child in childLines:
    result.add(toTraceEvent(child))

proc delegateEdge*(fromAgent, toAgent, traceId, turnId, route,
    reason: string): JsonNode =
  ## One orchestrator -> worker edge, shaped like the engine `route`
  ## event so `graph.js` lights it with the same code path.
  delegationEvent(fromAgent, toAgent, traceId, turnId, route, reason)

## T3 (S3,S4): the graph-builder write-back. The child proposes a graph,
## facts, trace events and tool intents; the parent decides what crosses.
## `no_compile:true` and the read-only capability allowlist are the
## parent's, put on the parcel it builds — never the child's, never a
## graph's — and the gate re-checks both plus the payload before the
## reply is answered. Nothing in this module compiles, installs, writes a
## `.so`, or opens `state.db`: the accepted `facts_to_keep` ride back as
## data for the orchestrator to consolidate, and the human still owns the
## `skill_graph_approve` path that compiles.

const graphBuilderCanRead* = @["validator_dryrun", "skillgen_dryrun"]
  ## The only read capabilities a graph-builder turn may hold: the graph
  ## validator and the skill generator, both dry runs in memory.

const graphBuilderCompileKeys* = @["compile", "install", "skillcompile",
  "skillinstall"]
  ## The keys that name an act only a human may authorize (S4). A payload
  ## that sets one truthy is refused whole, so a half-authorized graph
  ## never reaches the dashboard as if it were approved.

proc graphBuilderCapabilities*(): JsonNode =
  ## The capability block the parent puts on every graph-builder parcel:
  ## both dry runs, and no write of any kind. Built here, not read from
  ## the state, so a turn cannot widen what the role may do.
  var readable = newJArray()
  for cap in graphBuilderCanRead:
    readable.add(%cap)
  result = newJObject()
  result["can_read"] = readable
  result["can_write"] = newJArray()

proc isGraphBuilderRoute*(agent: string): bool =
  ## True for `graph-builder:<slug>`, the same rule `runWorkerCmd` uses to
  ## route the child. The bare role name is not a route: a graph-builder
  ## turn always names its skill.
  agent.startsWith(graphBuilderPrefix) and
    agent.len > graphBuilderPrefix.len

proc delegateGraphBuilderTaskLine*(traceId, turnId, task, context: string,
    goal, targets, contextCurated: JsonNode,
    timeoutMs = delegateDefaultTimeoutMs,
    maxToolCalls = delegateDefaultMaxToolCalls,
    model = ""): JsonNode =
  ## The `v=2` parcel the parent sends a graph-builder (S1,S2,S5): the
  ## goal, targets and curated context the orchestrator chose, the
  ## read-only capabilities, and `no_compile:true` (S4). The child never
  ## discovers targets and never widens its own capabilities.
  makeTaskLineV2(traceId, turnId, task, context, timeoutMs, maxToolCalls,
    goal, targets, contextCurated, graphBuilderCapabilities(), model, true)

type GraphBuilderWriteBack* = object
  ## The parent's verdict on one graph-builder `done`. On `ok` the reply
  ## and the proposals below are the turn's answer; on any failure every
  ## proposal stays empty, so a caller that forgot to check `ok` still
  ## cannot consolidate half a turn.
  ok*: bool
  error*: string
  reply*: string
  graphJson*: JsonNode
  validationReport*: JsonNode
  factsToKeep*: JsonNode
    ## The child's proposed facts, verbatim: data for the orchestrator's
    ## consolidation. This module never writes them to `state.db`.
  traceEvents*: JsonNode
    ## The proposals that name a known child type and are not a charge;
    ## the caller maps each through `delegateTracePairs` on `notify`.
  droppedTraceEvents*: int
    ## Proposals nothing could map (unknown type, or a `cost` the usage
    ## path already owns). Counted, never silently lost.
  usage*: JsonNode
    ## The turn's own token counts, `{}` when the child reported none.

proc capabilitiesError(caps: JsonNode, who: string): string =
  ## "" when `caps` stays inside the allowlist: reads may only name a dry
  ## run, and writes are never granted. Missing is fine (nothing
  ## claimed); malformed or wider is not.
  if caps.kind == JNull:
    return ""
  if caps.kind != JObject:
    return who & " capabilities must be an object"
  let write = caps.jget("can_write")
  if write.kind != JNull:
    if write.kind != JArray:
      return who & " capabilities.can_write must be an array"
    if write.len > 0:
      return who & " capabilities.can_write must stay empty"
  let read = caps.jget("can_read")
  if read.kind == JNull:
    return ""
  if read.kind != JArray:
    return who & " capabilities.can_read must be an array"
  for cap in read:
    if cap.kind != JString:
      return who & " capabilities.can_read must name capabilities"
    if cap.getStr() notin graphBuilderCanRead:
      return who & " capabilities.can_read allows only validator_dryrun " &
        "and skillgen_dryrun (got '" & cap.getStr() & "')"

proc parcelCapabilitiesError*(caps: JsonNode): string =
  ## T7: the parcel's capability block must equal the allowlist exactly:
  ## both dry runs present, nothing else, no writes. Missing is not
  ## "nothing claimed" here — the parent always puts the block on the
  ## wire, so a parcel without it never came from this parent.
  if caps.kind != JObject:
    return "graph-builder parcel capabilities must be an object"
  let write = caps.jget("can_write")
  if write.kind != JArray:
    return "graph-builder parcel capabilities.can_write must be an array"
  if write.len > 0:
    return "graph-builder parcel capabilities.can_write must stay empty"
  let read = caps.jget("can_read")
  if read.kind != JArray:
    return "graph-builder parcel capabilities.can_read must be an array"
  if read.len != graphBuilderCanRead.len:
    return "graph-builder parcel capabilities.can_read must name exactly " &
      "validator_dryrun and skillgen_dryrun"
  for cap in read:
    if cap.kind != JString or cap.getStr() notin graphBuilderCanRead:
      return "graph-builder parcel capabilities.can_read allows only " &
        "validator_dryrun and skillgen_dryrun"
  for want in graphBuilderCanRead:
    var found = false
    for cap in read:
      if cap.kind == JString and cap.getStr() == want:
        found = true
    if not found:
      return "graph-builder parcel capabilities.can_read must name exactly " &
        "validator_dryrun and skillgen_dryrun"
  ""

proc routeSlugError*(parcel: JsonNode, route: string): string =
  ## T7: the parcel's `goal.slug` must equal the route's slug suffix.
  ## The route is `graph-builder:<slug>`; a parcel for another slug
  ## (or none) never runs on this route, so a swapped parcel fails open.
  let prefix = graphBuilderPrefix
  if not route.startsWith(prefix) or route.len <= prefix.len:
    return "graph-builder route must name a skill slug"
  let want = route[prefix.len .. ^1].strip()
  if want.len == 0:
    return "graph-builder route must name a skill slug"
  let got = taskGoal(parcel).jget("slug")
  if got.kind != JString or got.getStr().strip() != want:
    return "graph-builder parcel slug '" & got.getStr().strip() &
      "' does not match route '" & route & "'"
  ""

proc modelMismatchError*(parcel, payload: JsonNode): string =
  ## T7: when the parcel names a model, the reported usage must not name
  ## another one. An unnamed parcel means "inherit", so any reported
  ## model passes there; a named parcel pins the ledger to that model.
  let asked = taskGraphBuilderModel(parcel)
  if asked.len == 0:
    return ""
  let usage = payload.jget("usage")
  if usage.kind != JObject:
    return ""
  let reported = usage.jget("model")
  if reported.kind == JNull:
    return ""
  if reported.kind != JString:
    return "graph-builder usage.model must be a string"
  if reported.getStr().strip().len > 0 and reported.getStr() != asked:
    return "graph-builder usage.model '" & reported.getStr() &
      "' does not match parcel model '" & asked & "'"
  ""

proc containsCompileKey*(node: JsonNode): bool =
  ## T7: true when any object in `node` carries a truthy compile/install
  ## key, at any depth. The top-level payload check stays where it is;
  ## this catches the same ask nested inside `graph_json`.
  case node.kind
  of JObject:
    for key in graphBuilderCompileKeys:
      if extraTruthy(node.jget(key)):
        return true
    for _, v in node:
      if containsCompileKey(v):
        return true
    false
  of JArray:
    for v in node:
      if containsCompileKey(v):
        return true
    false
  else:
    false

proc compileIntentError(node: JsonNode): string =
  ## "" when nothing in `node` asks to compile or install. Truthy means a
  ## non-empty string/container or `true`, so `compile: []` is not a
  ## request and `skillinstall: true` is.
  if node.kind != JObject:
    return ""
  for key in graphBuilderCompileKeys:
    if extraTruthy(node.jget(key)):
      return "graph-builder payload asks to " & key &
        ": compiling stays behind the human skill_graph_approve"
  let noCompile = node.jget("no_compile")
  if noCompile.kind == JBool and not noCompile.getBool():
    return "graph-builder payload asks to compile: no_compile:true is " &
      "the parent's promise, not the child's to revoke"
  ""

proc graphBuilderWriteBack*(parcel, payload: JsonNode): GraphBuilderWriteBack =
  ## The parent's verdict on one graph-builder `done`. `parcel` is the
  ## exact `v=2` line this turn sent, so the gate checks what crossed the
  ## wire instead of what the child says about it; `payload` is the
  ## `done` payload (`delegateDonePayload`).
  ##
  ## Fail-open, in this order: a parcel without `no_compile:true` (S4), a
  ## parcel capability block that is not exactly the allowlist (T7), a
  ## payload asking to compile or install (top level or nested in
  ## `graph_json`, T7), a reported model that is not the parcel's model
  ## (T7), an invalid or unhappy `validation_report`, a `graph_json`
  ## the existing validator refuses, a non-empty `tool_intents` (the
  ## child proposes no effects at all), and a blank reply. Each sets
  ## `error` and leaves every proposal empty, so the caller answers
  ## `fail_open` and triage falls back to the loop.
  result = GraphBuilderWriteBack(graphJson: %*{}, validationReport: %*{},
    factsToKeep: %*[], traceEvents: newJArray(), usage: %*{})
  let noCompile = parcel.jget("no_compile")
  if noCompile.kind != JBool or not noCompile.getBool():
    result.error = "graph-builder parcel must set no_compile:true"
    return
  let parcelCaps = parcelCapabilitiesError(parcel.jget("capabilities"))
  if parcelCaps.len > 0:
    result.error = parcelCaps
    return
  if payload.kind != JObject:
    result.error = "graph-builder done payload must be an object"
    return
  let payloadCaps = capabilitiesError(payload.jget("capabilities"),
    "graph-builder payload")
  if payloadCaps.len > 0:
    result.error = payloadCaps
    return
  let intent = compileIntentError(payload)
  if intent.len > 0:
    result.error = intent
    return
  let modelGap = modelMismatchError(parcel, payload)
  if modelGap.len > 0:
    result.error = modelGap
    return
  let report = payload.jget("validation_report")
  if report.kind != JObject or report.jget("ok").kind != JBool:
    result.error = "invalid validation_report: the parent needs {ok, errors}"
    return
  if not report.jget("ok").getBool():
    result.error = "invalid validation_report: the validator refused the graph"
    return
  let graph = payload.jget("graph_json")
  if graph.kind != JObject:
    result.error = "graph_json failed validation: not an object"
    return
  if containsCompileKey(graph):
    result.error = "graph-builder graph_json asks to compile: compiling " &
      "stays behind the human skill_graph_approve"
    return
  try:
    discard validateSkillGraph(graph)
  except CatchableError as exc:
    result.error = "graph_json failed validation: " & exc.msg
    return
  let intents = payload.jget("tool_intents")
  if intents.kind != JArray or intents.len > 0:
    result.error = "graph-builder tool_intents must stay empty"
    return
  result.reply = payload.jget("reply").getStr()
  if result.reply.strip().len == 0:
    result.error = "graph-builder answered nothing"
    return
  result.graphJson = graph
  result.validationReport = report
  let facts = payload.jget("facts_to_keep")
  if facts.kind == JArray:
    result.factsToKeep = facts
  let usage = payload.jget("usage")
  if usage.kind == JObject:
    result.usage = usage
  var accepted = newJArray()
  let traces = payload.jget("trace_events")
  if traces.kind == JArray:
    for ev in traces:
      if ev.kind != JObject:
        inc result.droppedTraceEvents
        continue
      let kind = ev.jget("type").getStr()
      if kind notin childTypes or kind == "cost":
        # A proposal nothing here can map, or a charge the usage path
        # already owns: counted as dropped so one call is one charge.
        inc result.droppedTraceEvents
        continue
      accepted.add(ev)
  result.traceEvents = accepted
  result.ok = true

proc graphBuilderAnswer(agent, traceId, turnId, route, reason: string,
    parcel: JsonNode, outcome: WorkerOutcome, notify: Observer): JsonNode =
  ## One graph-builder turn through the gate: the reply plus the accepted
  ## proposals on success, `%*{"fail_open": true}` plus a
  ## `delegation_error` on anything the parent cannot vouch for.
  ##
  ## T7: the parcel slug must match the route, the `done` line must be
  ## stamped for that same route, and a parcel-named model pins every
  ## cost line that names one. Anything else fails open before the
  ## write-back runs, so a swapped parcel or a mispriced charge never
  ## reaches it.
  ##
  ## OCR GATE: the vetted done is the SELECTED done — the very line
  ## `delegateDonePayload` accepts (`delegateDoneLine`) — and it fails
  ## closed on agent, trace id and turn id alike. Checking the last
  ## done overall meant a foreign reply-bearing done ahead of an
  ## empty matching one passed unstamped, and an agentless done
  ## passed on the length guard.
  proc failWith(error: string): JsonNode =
    if not notify.isNil:
      notify("delegation_error",
        %*{"agent": agent, "route": route, "reason": reason,
           "error": error, "trace_id": traceId, "turn_id": turnId})
    %*{"fail_open": true}
  let slugGap = routeSlugError(parcel, route)
  if slugGap.len > 0:
    return failWith(slugGap)
  let doneLine = delegateDoneLine(outcome.childLines)
  if doneLine.kind != JObject:
    return failWith("graph-builder done line missing or carries no reply")
  let doneAgent = doneLine.jget("agent").getStr()
  if doneAgent != route:
    return failWith("graph-builder done agent '" & doneAgent &
      "' does not match route '" & route & "'")
  if doneLine.jget("trace_id").getStr() != traceId:
    return failWith("graph-builder done trace_id '" &
      doneLine.jget("trace_id").getStr() &
      "' does not match this turn '" & traceId & "'")
  if doneLine.jget("turn_id").getStr() != turnId:
    return failWith("graph-builder done turn_id '" &
      doneLine.jget("turn_id").getStr() &
      "' does not match this turn '" & turnId & "'")
  let askedModel = taskGraphBuilderModel(parcel)
  if askedModel.len > 0:
    for child in outcome.childLines:
      if child.kind != JObject or child.jget("type").getStr() != "cost":
        continue
      let got = child.jget("payload").jget("model")
      if got.kind == JString and got.getStr().strip().len > 0 and
          got.getStr() != askedModel:
        if not notify.isNil:
          notify("delegation_error",
            %*{"agent": agent, "route": route, "reason": reason,
               "error": "graph-builder cost model '" & got.getStr() &
                 "' does not match parcel model '" & askedModel & "'",
               "trace_id": traceId, "turn_id": turnId})
        return %*{"fail_open": true}
  let wb = graphBuilderWriteBack(parcel, delegateDonePayload(outcome.childLines))
  if not wb.ok:
    if not notify.isNil:
      notify("delegation_error",
        %*{"agent": agent, "route": route, "reason": reason,
           "error": wb.error, "trace_id": traceId, "turn_id": turnId})
    return %*{"fail_open": true}
  if not notify.isNil:
    var proposals: seq[JsonNode] = @[]
    for ev in wb.traceEvents:
      proposals.add(makeChildLine(ev.jget("type").getStr(), traceId,
        turnId, agent, outcome.pid, ev.jget("payload")))
    # Exactly one cost, emitted only now that the gate has passed
    # (OCR GATE check-then-notify): the worker's own vetted cost line
    # when it sent one, else the payload usage as a cost line — one
    # mapping, one ledger row, never two for one call, never zero
    # when the turn spent.
    var ownCost: JsonNode
    for child in outcome.childLines:
      if child.kind == JObject and child.jget("type").getStr() == "cost":
        ownCost = child
        break
    if not ownCost.isNil:
      proposals.add(ownCost)
    elif wb.usage.kind == JObject and wb.usage.len > 0:
      proposals.add(makeChildLine("cost", traceId, turnId, agent,
        outcome.pid, wb.usage))
    if proposals.len > 0:
      for pair in delegateTracePairs(proposals):
        notify(pair.kind, pair.ev)
  result = newJObject()
  result["reply"] = %wb.reply
  result["tool_calls"] = newJArray()
  result["iterations"] = %1
  result["graph_json"] = wb.graphJson
  result["validation_report"] = wb.validationReport
  result["facts_to_keep"] = wb.factsToKeep
  result["trace_events"] = wb.traceEvents
  result["trace_events_dropped"] = %wb.droppedTraceEvents

## T4 (S5): the graph-builder turn as a phase-1 A2A task. `message/send`
## carries the `v=2` parcel (the supervisor writes the request's params),
## and `tasks/get` reads the supervised turn back: the state, the `done`
## artifacts, the events and the cost. `tasks/cancel` is the supervisor's
## kill path — `timedOut` — so cancel and deadline are one mapping, and
## both fail open.

proc a2aTaskState*(outcome: WorkerOutcome): string =
  ## `tasks/get`'s `status.state` for one supervised turn. `canceled` is
  ## the supervisor's kill (a deadline or a cancel request: the same
  ## path); `failed` is any supervision that cannot answer — non-zero
  ## exit, no valid child line, or no reply; `completed` needs a `done`
  ## reply, so nothing empty ever reads as a finished task.
  if outcome.timedOut:
    return "canceled"
  if outcome.shouldFailOpen:
    return "failed"
  if delegateReply(outcome.childLines).strip().len == 0:
    return "failed"
  "completed"

proc a2aTaskError*(state: string, outcome: WorkerOutcome): string =
  ## The one reason a non-completed task puts on `delegation_error`: the
  ## A2A state plus the supervisor's own words, so the turn says what the
  ## task ended as without hiding why the process stopped.
  let why =
    if outcome.error.len > 0: outcome.error
    elif state == "canceled": "worker canceled"
    else: "no reply"
  "A2A task " & state & ": " & why

proc a2aTaskFromOutcome*(taskId: string, outcome: WorkerOutcome): JsonNode =
  ## The `tasks/get` result for one supervised turn: the `done` payload as
  ## the task's artifacts, the `event`/`text` payloads as events, and the
  ## `cost` payloads as cost, in wire order. The payloads already carry
  ## the trace id, turn id, agent and pid, so identity stays the parent's
  ## and no second copy is minted here.
  let artifacts = delegateDonePayload(outcome.childLines)
  var events = newJArray()
  var cost = newJArray()
  for child in outcome.childLines:
    if child.kind != JObject:
      continue
    let payload = child.jget("payload")
    case child.jget("type").getStr()
    of "event", "text": events.add(payload)
    of "cost": cost.add(payload)
    else: discard
  makeA2aTask(taskId, a2aTaskState(outcome), artifacts, events, cost)

proc makeDelegateFn*(agent, binary, traceId, turnId: string,
    runner: WorkerRunner, timeoutMs = delegateDefaultTimeoutMs,
    maxToolCalls = delegateDefaultMaxToolCalls,
    timeoutSec = -1, model = "",
    contextFn: ContextFn = nil,
    extra: seq[string] = @[]): DelegateFn =
  ## Live `DelegateFn` for the triage binder. Builds the task line,
  ## emits the `delegation` edge on the graph `notify` (which already
  ## fans out to `Tracer.event`), supervises one worker, re-emits
  ## every child pair, and answers through the existing `result` path.
  ## `shouldFailOpen` answers `%*{"fail_open": true}` so the
  ## `delegate_agent` node emits an empty patch and the binder returns
  ## `(false, _)` — the plain loop answers, same as any broken graph.
  ## An empty reply (error-only or text-only with exit 0) also fails
  ## open: an answered turn with no reply would read as success.
  ## A route that is not this delegate's agent never spawns: one
  ## `makeDelegateFn` serves one agent, and the live binder must bind
  ## one per enabled agent. `model` (T19) rides the task line as the
  ## child's model override; empty keeps the parent's model, which is
  ## what every caller gets today. `contextFn` (T21-D) fills the task
  ## line from gated retrieval, truncated and marked; nil keeps today's
  ## empty `context`.
  ##
  ## T3: a `graph-builder:<slug>` route gets the `v=2` parcel the parent
  ## builds (`delegateGraphBuilderTaskLine`), and its `done` payload goes
  ## through `graphBuilderWriteBack` before it is answered: the reply and
  ## the accepted facts/proposals on success, `fail_open` plus a
  ## `delegation_error` on anything the gate refuses. Every other route
  ## keeps the v1 line and the slice-1 answer byte for byte.
  ##
  ## T4: that same graph-builder turn travels as one A2A `message/send`.
  ## The request's `params` ARE the parcel, so `runWorker` still writes one
  ## `v=2` line on stdin (the child contract is untouched), and the turn
  ## is read back as a `tasks/get` task. A `canceled` (the supervisor's
  ## kill) or `failed` task fails open here with the A2A state and the
  ## supervisor's reason on `delegation_error`; only a `completed` task
  ## reaches the T3 gate, so no refusal path skips it.
  result = proc(state: JsonNode, notify: Observer): JsonNode {.closure.} =
    let wanted = state.jget("route").getStr(agent)
    if wanted != agent:
      # Never run the wrong worker: no edge, no spawn, fail open to
      # the loop — the same answer as if no delegate were bound.
      return %*{"fail_open": true}
    let task = state.jget("message").getStr()
    let route = wanted
    let reason = state.jget("triage_reason").getStr("delegated")
    let budgetMs = delegateTimeoutMsFor(agent, timeoutMs)
    let secs = if timeoutSec > 0: timeoutSec
               else: delegateTimeoutSec(budgetMs)
    if not notify.isNil:
      notify("delegation",
        delegateEdge("orchestrator", agent, traceId, turnId, route,
          reason))
    let contextText = if contextFn.isNil: ""
                      else: truncateContext(contextFn(task))
    let graphBuilder = isGraphBuilderRoute(agent)
    let parcel =
      if graphBuilder:
        delegateGraphBuilderTaskLine(traceId, turnId, task, contextText,
          state.jget("goal"), state.jget("targets"),
          state.jget("context_curated"), budgetMs, maxToolCalls, model)
      else:
        delegateTaskLine(traceId, turnId, task, contextText, budgetMs,
          maxToolCalls, model)
    # The A2A frame is the parent's: the supervisor carries the request's
    # params, so the same parcel crosses the wire and the same turn names
    # the task.
    var wire = parcel
    if graphBuilder:
      wire = a2aSendParcel(makeA2aMessageSend(turnId, parcel))
    let outcome = runWorker(delegateArgv(binary, agent), wire, secs, runner)
    # OCR GATE check-then-notify: a graph-builder turn's raw child
    # lines stay unemitted until the gate below has passed — the
    # tracer books a raw `cost` the moment it lands, so fanning out
    # first charged refused, canceled and mispriced turns alike.
    # On failure only `delegation_error` speaks; on success
    # `graphBuilderAnswer` emits the vetted proposals (and exactly
    # one cost). Every other route keeps the raw fan-out byte for
    # byte, before its own fail-open checks.
    if not graphBuilder:
      for pair in delegateTracePairs(outcome.childLines):
        if not notify.isNil:
          notify(pair.kind, pair.ev)
    if graphBuilder:
      let a2aTask = a2aTaskFromOutcome(turnId, outcome)
      let taskState = a2aTask["status"]["state"].getStr()
      if taskState != "completed":
        # `tasks/cancel` and the supervisor's deadline are the same kill
        # path: fail open with the state on the turn and no reply.
        if not notify.isNil:
          notify("delegation_error",
            %*{"agent": agent, "route": route, "reason": reason,
               "pid": outcome.pid,
               "error": a2aTaskError(taskState, outcome),
               "trace_id": traceId, "turn_id": turnId})
        return %*{"fail_open": true}
      return graphBuilderAnswer(agent, traceId, turnId, route, reason,
        parcel, outcome, notify)
    if outcome.shouldFailOpen:
      # A worker that ran and failed leaves its reason on the turn:
      # timeout, non-zero exit, or no valid child lines. Silent only
      # when no worker ran (route mismatch) or it answered without a
      # claim (empty reply) — those are routing, not failure.
      if outcome.error.len > 0 and not notify.isNil:
        notify("delegation_error",
          %*{"agent": agent, "route": route, "reason": reason,
             "pid": outcome.pid,
             "error": outcome.error, "trace_id": traceId,
             "turn_id": turnId})
      return %*{"fail_open": true}
    let res = delegateLoopResult(outcome.childLines)
    if res.reply.strip().len == 0:
      # Covers error-only, text-only, done-without-reply, and
      # whitespace-only: answering any of those would read as success.
      # Known cost: a worker that already ran tools and then ends
      # empty reruns the full local loop (fail-open duplicates work
      # instead of dropping the turn). No reply, no claim.
      return %*{"fail_open": true}
    %*{"reply": res.reply, "tool_calls": %res.toolCalls,
        "iterations": res.iterations}

proc makeLiveDelegateFn*(agent, binary: string,
    getTraceId: proc(): string {.closure.},
    runner: WorkerRunner,
    timeoutMs = delegateDefaultTimeoutMs,
    maxToolCalls = delegateDefaultMaxToolCalls,
    timeoutSec = -1, model = "",
    contextFn: ContextFn = nil): DelegateFn =
  ## Per-call twin of `makeDelegateFn`, for a binder that outlives one
  ## turn (`buildCliApp` binds this at startup and every later turn runs
  ## through it): the trace id is READ on each call — `getTraceId` is the
  ## orchestrator's `tracer.turnId`, "" outside a turn — and the turn id
  ## is minted per delegation, so two delegated runs never share an id.
  ## `trace` owns the minting and does not import this module, so there
  ## is no cycle. Everything else is `makeDelegateFn`'s by construction:
  ## the route guard, the edge, the child pairs, and the fail-open.
  ## A nil reader answers an empty trace id instead of raising.
  ## `model` (T19) is forwarded verbatim: the override belongs to the
  ## agent this fn runs, exactly like its route guard. `contextFn`
  ## (T21-D) is forwarded the same way: the snapshot belongs to the
  ## message this call carries.
  result = proc(state: JsonNode, notify: Observer): JsonNode {.closure.} =
    let traceId = if getTraceId.isNil: "" else: getTraceId()
    makeDelegateFn(agent, binary, traceId, trace.mintTurnId(), runner,
      timeoutMs, maxToolCalls, timeoutSec, model, contextFn)(state, notify)

proc makeDelegateDispatcher*(delegates: Delegates): DelegateFn =
  ## One `DelegateFn` in front of N agents (slice T17). The state's
  ## `route` picks the delegate that owns it — `delegateForRoute` is the
  ## one owner of that rule, shared with the graph node — so a binder can
  ## hand the graph ONE seam while every enabled agent still runs its own
  ## worker. Order is the caller's and the first match wins (the table
  ## comes from `workerAgents`, already ordered and deduped). A route no
  ## entry owns answers `%*{"fail_open": true}` — the same answer as no
  ## delegate at all, never another agent's worker. A nil entry is
  ## skipped, so an unwired agent fails open instead of raising.
  result = proc(state: JsonNode, notify: Observer): JsonNode {.closure.} =
    let fn = delegateForRoute(state.jget("route").getStr(), delegates, nil)
    if fn.isNil:
      return %*{"fail_open": true}
    fn(state, notify)

proc liveDelegateFor*(candidates: seq[string], binary: string,
    getTraceId: proc(): string {.closure.},
    runner: WorkerRunner,
    timeoutMs = delegateDefaultTimeoutMs,
    maxToolCalls = delegateDefaultMaxToolCalls,
    timeoutSec = -1, model = "",
    contextFn: ContextFn = nil,
    extra: seq[string] = @[]): DelegateFn =
  ## The seam the binder passes to `triageGraphTurn`: nil unless a
  ## candidate agent has a real worker, else ONE dispatcher holding a live
  ## `DelegateFn` per worker, so the state's `route` decides which agent
  ## runs instead of the first one always winning. `delegateWorkers` holds
  ## one name today, so production binds a single live fn and the table is
  ## what a second worker inherits; every live fn keeps its own route
  ## guard as the last line of defence. `model` (T19) reaches every
  ## worker in the table: one binder, one override, no per-agent flag to
  ## keep in sync. Empty is today's behaviour — each child inherits the
  ## parent's model. `contextFn` (T21-D) reaches every worker the same
  ## way; nil keeps today's empty `context`. `extra` (T2 plugin workers)
  ## carries `plugin:<name>` routes with a loaded eligible manifest;
  ## empty keeps only the builtin workers.
  let workers = workerAgents(candidates, extra)
  if workers.len == 0:
    return nil
  var delegates: Delegates = @[]
  for agent in workers:
    delegates.add((agent: agent,
      fn: makeLiveDelegateFn(agent, binary, getTraceId, runner, timeoutMs,
        maxToolCalls, timeoutSec, model, contextFn)))
  makeDelegateDispatcher(delegates)
