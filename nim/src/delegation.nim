## Delegation contract — lot 1 T1.1: parent <-> worker over stdio JSON.
##
## One user turn = one `trace_id`. The orchestrator mints it (reuse
## `trace.mintTurnId`) and passes it down. Only the orchestrator writes
## to `.waku/traces/`, `usage.jsonl`, and the DB; workers never touch
## runtime data directly. Workers emit events on stdout, the parent
## aggregates them into the turn `meta`.
##
## Wire format (one JSON object per line, raw UTF-8 with `$`, like the
## trace JSONL):
##
## parent -> child on stdin:
##   {"v":1,"trace_id":"t_..","turn_id":"t_..","task":"...","context":"",
##    "budget":{"timeout_ms":30000,"max_tool_calls":8}}
##
## child -> parent on stdout (`type` in `text|event|cost|done|error`):
##   {"v":1,"type":"event","trace_id":"t_..","turn_id":"t_..",
##    "agent":"gather","pid":0,"payload":{...}}
##
## `pid` is filled by the parent when it can observe the child pid; a
## worker may leave it 0. This module stays pure and offline: build,
## parse, and validate only. No spawning, no file IO, no `getpid`
## (that would widen the dependency surface), so tests stay
## deterministic.
##
## T4 (S5) adds the phase-1 A2A framing, and it stays just as pure: the
## parent wraps the `v=2` parcel in a JSON-RPC 2.0 `message/send` request
## and reads the supervised turn back as a `tasks/get` task. There is no
## network, no `agent.json`, no SSE and no new dependency here.

import std/json
import std/strutils

import ./wire

const delegationVersion* = 1
const delegationVersionV2* = 2

proc isSupportedVersion*(v: int): bool =
  v == delegationVersion or v == delegationVersionV2

const childTypes* = @["text", "event", "cost", "done", "error"]

proc isKnownChildType*(t: string): bool =
  t in childTypes

proc makeTaskLine*(traceId, turnId, task, context: string, timeoutMs,
    maxToolCalls: int): JsonNode =
  ## One stdin line for the worker. Empty task is allowed here (the
  ## worker rejects it); transport must not lose the turn either way.
  %*{"v": delegationVersion, "trace_id": traceId, "turn_id": turnId,
      "task": task, "context": context,
      "budget": {"timeout_ms": timeoutMs, "max_tool_calls": maxToolCalls}}

proc taskMessage*(task: JsonNode): string =
  ## The user text of a well-formed task line (`task` on the wire, not
  ## to confuse with the triage state key `message`). Missing or
  ## non-string reads as "" — an empty task fails open downstream.
  task.jget("task").getStr("")

proc parseTaskLine*(node: JsonNode, err: var string): bool =
  ## Structural validation only. Returns true when the node is a
  ## well-formed task line; otherwise false with `err` naming the
  ## first missing or mistyped field.
  if node.kind != JObject:
    err = "task line must be an object"
    return false
  if node.jget("v").getInt(-1) notin [delegationVersion, delegationVersionV2]:
    err = "unsupported v"
    return false
  if node.jget("trace_id").getStr().len == 0:
    err = "missing trace_id"
    return false
  if node.jget("turn_id").getStr().len == 0:
    err = "missing turn_id"
    return false
  if node.jget("task").kind != JString:
    err = "missing task"
    return false
  let budget = node.jget("budget")
  if budget.kind != JObject:
    err = "missing budget"
    return false
  if budget.jget("timeout_ms").kind != JInt:
    err = "missing budget.timeout_ms"
    return false
  if budget.jget("max_tool_calls").kind != JInt:
    err = "missing budget.max_tool_calls"
    return false
  if node.jget("v").getInt() == delegationVersionV2:
    let goal = node.jget("goal")
    if goal.kind != JNull and goal.kind != JObject:
      err = "bad goal"
      return false
    let targets = node.jget("targets")
    if targets.kind != JNull and targets.kind != JArray:
      err = "bad targets"
      return false
    let curated = node.jget("context_curated")
    if curated.kind != JNull and curated.kind != JObject:
      err = "bad context_curated"
      return false
    let caps = node.jget("capabilities")
    if caps.kind != JNull and caps.kind != JObject:
      err = "bad capabilities"
      return false
    let nc = node.jget("no_compile")
    if nc.kind != JNull and nc.kind != JBool:
      err = "bad no_compile"
      return false
    let model = node.jget("model")
    if model.kind != JNull and model.kind != JString:
      err = "bad model"
      return false
  err = ""
  true

proc makeTaskLineV2*(traceId, turnId, task, context: string, timeoutMs,
    maxToolCalls: int, goal, targets, contextCurated, capabilities: JsonNode,
    model: string, noCompile: bool): JsonNode =
  ## One v2 stdin line for graph-builder. v1 readers ignore the new
  ## keys; v2 readers get explicit goal, targets, curated context,
  ## capabilities and the human-gated no_compile flag. Empty model
  ## puts no key on the wire, like delegateTaskLine, so old workers
  ## read "inherit" and new workers reading an old line read defaults.
  result = %*{"v": delegationVersionV2, "trace_id": traceId,
      "turn_id": turnId, "task": task, "context": context,
      "budget": {"timeout_ms": timeoutMs, "max_tool_calls": maxToolCalls},
      "goal": goal, "targets": targets,
      "context_curated": contextCurated, "capabilities": capabilities,
      "no_compile": noCompile}
  if result["goal"].kind == JNull:
    result["goal"] = %*{}
  if result["targets"].kind == JNull:
    result["targets"] = %*[]
  if result["context_curated"].kind == JNull:
    result["context_curated"] = %*{}
  if result["capabilities"].kind == JNull:
    result["capabilities"] = %*{"can_read": [], "can_write": []}
  if model.strip().len > 0:
    result["model"] = %model

proc taskGoal*(task: JsonNode): JsonNode =
  let g = task.jget("goal")
  if g.kind == JObject: g else: %*{}

proc taskTargets*(task: JsonNode): JsonNode =
  let t = task.jget("targets")
  if t.kind == JArray: t else: %*[]

proc taskContextCurated*(task: JsonNode): JsonNode =
  let c = task.jget("context_curated")
  if c.kind == JObject: c else: %*{}

proc taskCapabilities*(task: JsonNode): JsonNode =
  ## The parcel's capability block, rebuilt deny-by-default (OCR
  ## GATE): a missing or mistyped block reads as no capabilities at
  ## all, and each list keeps only its string entries — a malformed
  ## `{can_read: "...", can_write: 123}` can never widen what a
  ## graph-builder turn may do by passing through verbatim. A
  ## well-formed block survives unchanged.
  result = %*{"can_read": [], "can_write": []}
  let c = task.jget("capabilities")
  if c.kind != JObject:
    return
  for key in ["can_read", "can_write"]:
    let entries = c.jget(key)
    if entries.kind != JArray:
      continue
    var kept = newJArray()
    for entry in entries:
      if entry.kind == JString:
        kept.add(entry)
    result[key] = kept

proc taskNoCompile*(task: JsonNode): bool =
  ## Fail closed (OCR GATE): only an explicit JSON `false` permits
  ## compilation. Missing, null or mistyped `no_compile` reads as
  ## true — compiling stays behind the human gate unless the parcel
  ## itself, in so many words, says otherwise.
  let n = task.jget("no_compile")
  if n.kind == JBool: n.getBool() else: true

proc makeGraphBuilderPayload*(reply: string, graphJson, validationReport,
    factsToKeep, toolIntents, traceEvents, usage, logs: JsonNode): JsonNode =
  ## One v2 done payload for graph-builder. All slots are explicit so
  ## the parent can validate without re-running the worker. Missing
  ## slots coerce to empty containers, never to a half-drawn row.
  var g = graphJson
  if g.kind != JObject:
    g = %*{}
  var vr = validationReport
  if vr.kind != JObject:
    vr = %*{"ok": false, "errors": []}
  var f = factsToKeep
  if f.kind != JArray:
    f = %*[]
  var ti = toolIntents
  if ti.kind != JArray:
    ti = %*[]
  var te = traceEvents
  if te.kind != JArray:
    te = %*[]
  var u = usage
  if u.kind != JObject:
    u = %*{}
  var l = logs
  if l.kind != JArray:
    l = %*[]
  %*{"reply": reply, "graph_json": g, "validation_report": vr,
      "facts_to_keep": f, "tool_intents": ti, "trace_events": te,
      "usage": u, "logs": l}

proc makeChildLine*(childType, traceId, turnId, agent: string, pid: int,
    payload: JsonNode): JsonNode =
  ## One stdout line from the worker. `payload` must be an object;
  ## non-object payloads become `{}` rather than a half-drawn row.
  var safe = payload
  if safe.kind != JObject:
    safe = %*{}
  %*{"v": delegationVersion, "type": childType, "trace_id": traceId,
      "turn_id": turnId, "agent": agent, "pid": pid, "payload": safe}

proc parseChildLine*(node: JsonNode, err: var string): bool =
  ## Structural validation only. `pid` may be 0 (unknown); `agent`
  ## must name the worker; `type` must be a known child type.
  if node.kind != JObject:
    err = "child line must be an object"
    return false
  if node.jget("v").getInt(-1) notin [delegationVersion, delegationVersionV2]:
    err = "unsupported v"
    return false
  if not isKnownChildType(node.jget("type").getStr()):
    err = "unknown type"
    return false
  if node.jget("trace_id").getStr().len == 0:
    err = "missing trace_id"
    return false
  if node.jget("turn_id").getStr().len == 0:
    err = "missing turn_id"
    return false
  if node.jget("agent").getStr().len == 0:
    err = "missing agent"
    return false
  if node.jget("pid").kind != JInt:
    err = "missing pid"
    return false
  if node.jget("payload").kind != JObject:
    err = "missing payload"
    return false
  err = ""
  true

## T4 (S5): minimal A2A over the same stdio transport. Phase 1 adds no
## network. The parent frames the `v=2` parcel it already builds as one
## JSON-RPC 2.0 `message/send` request, and the supervisor writes that
## request's `params` — the parcel itself — so the child half keeps
## reading exactly one v2 line and no worker changes. The supervised turn
## comes back as a task (`tasks/get`): the state, the `done` artifacts,
## the events and the cost are the child lines it emitted. `tasks/cancel`
## names the same task, and the cancel is the supervisor's own kill path
## (a deadline), which the parent answers fail-open like any timeout.
## Phase 2 owns `agent.json`, HTTP and SSE; nothing here dials anywhere.

const graphBuilderAgentPrefix* = "graph-builder:"
  ## The `--agent` prefix that routes a spawn to the graph-builder clone:
  ## the worker side reads it, and the parent side gates the phase-2 A2A
  ## surface on it.

const a2aJsonRpcVersion* = "2.0"
const a2aMessageSend* = "message/send"
const a2aTasksGet* = "tasks/get"
const a2aTasksCancel* = "tasks/cancel"
const a2aMethods* = @[a2aMessageSend, a2aTasksGet, a2aTasksCancel]
  ## The three methods phase 1 speaks. Anything else is not A2A here.
const a2aTaskStates* = @["submitted", "working", "completed", "failed",
  "canceled"]
  ## The A2A lifecycle. Phase 1 only ever answers the three terminal ones:
  ## the parent speaks after supervision, so `submitted`/`working` are
  ## vocabulary a phase-2 server may use while a turn is still live.

proc isA2aMethod*(meth: string): bool =
  meth in a2aMethods

proc makeA2aRequest*(id, meth: string, params: JsonNode): JsonNode =
  ## One JSON-RPC 2.0 request. `id` is the turn id, so the request, the
  ## A2A task and the one supervised process correlate without a registry.
  ## `params` must be an object; anything else rides as `{}` rather than a
  ## request nobody can read.
  let safe = if params.kind == JObject: params else: %*{}
  %*{"jsonrpc": a2aJsonRpcVersion, "id": id, "method": meth,
      "params": safe}

proc makeA2aMessageSend*(id: string, parcel: JsonNode): JsonNode =
  ## `message/send` for one `v=2` parcel (S5): the parcel IS the `params`,
  ## so the object the parent validated is the object that crosses the
  ## wire. `parseTaskLine` is what says a parcel is valid; the pins call
  ## it on `params`, so an invalid parcel can never be framed as sent.
  makeA2aRequest(id, a2aMessageSend, parcel)

proc a2aSendParcel*(request: JsonNode): JsonNode =
  ## The `v=2` parcel a `message/send` request carries: its `params`. This
  ## is the exact object the supervisor writes on stdin, so phase 1 keeps
  ## the child contract byte for byte. `{}` for anything that is not a
  ## JSON-RPC 2.0 `message/send`: nothing can run it, and the caller fails
  ## open exactly like a worker that never answered.
  if request.kind == JObject and
      request.jget("jsonrpc").getStr() == a2aJsonRpcVersion and
      request.jget("method").getStr() == a2aMessageSend:
    let params = request.jget("params")
    if params.kind == JObject:
      return params
  %*{}

proc makeA2aTasksGet*(id, taskId: string): JsonNode =
  ## `tasks/get` for the task a turn minted. The task id is the `turn_id`:
  ## one turn is one supervised process, so no separate registry exists.
  makeA2aRequest(id, a2aTasksGet, %*{"id": taskId})

proc makeA2aTasksCancel*(id, taskId: string): JsonNode =
  ## `tasks/cancel` for the same task. Phase 1 has no live-task registry:
  ## cancel is the supervisor's kill path (`timedOut`), the one answer a
  ## deadline already produces, and it fails open like any timeout.
  makeA2aRequest(id, a2aTasksCancel, %*{"id": taskId})

proc makeA2aTask*(taskId, state: string, artifacts, events,
    cost: JsonNode): JsonNode =
  ## One `tasks/get` result: the id, the lifecycle `state`, and the three
  ## payload groups a supervised turn produced — the `done` payload
  ## (`artifacts`), the `event`/`text` payloads in wire order, and the
  ## `cost` payloads in wire order. A state this module cannot name reads
  ## as `failed`, so an unknown task never looks finished; non-object
  ## artifacts and non-array groups coerce to empty, so no row is
  ## half-drawn.
  let safeState = if state in a2aTaskStates: state else: "failed"
  let safeArtifacts = if artifacts.kind == JObject: artifacts else: %*{}
  let safeEvents = if events.kind == JArray: events else: newJArray()
  let safeCost = if cost.kind == JArray: cost else: newJArray()
  %*{"id": taskId, "status": {"state": safeState},
      "artifacts": safeArtifacts, "events": safeEvents, "cost": safeCost}
