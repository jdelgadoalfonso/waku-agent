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
  let c = task.jget("capabilities")
  if c.kind == JObject: c
  else: %*{"can_read": [], "can_write": []}

proc taskNoCompile*(task: JsonNode): bool =
  let n = task.jget("no_compile")
  if n.kind == JBool: n.getBool() else: false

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
