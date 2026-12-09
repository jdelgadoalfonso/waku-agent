## Worker graph-builder — T2: a skill graph as a headless worker turn.
##
## Pure turn logic for `waku --role worker --agent graph-builder:<slug>`,
## mirroring `worker_gather.nim` and `worker_plugin.nim`. The live
## entrypoint (stdin read, `buildWorkerApp`, the model draft, stdout
## write) stays in `waku.nim` so this module and its tests stay offline:
## inject `ValidateFn` and `GenerateFn`, get back the exact child lines
## to emit.
##
## - valid task -> `event` (graph ready), a `cost` line when the draft
##   reported token counts, then `done` with the graph-builder payload
##   (`graph_json`, `validation_report`, proposals, usage, logs)
## - invalid task, a failing generator/validator or an empty reply ->
##   `error` (after `cost` when an empty answer still spent tokens),
##   never raises
##
## Read-only by construction: the generator authors text, the validator
## dry-runs `validateSkillGraph` + `generateSkillNim` (live), and this
## module has no store, no outbox and no compile step to call. The
## parent owns `state.db`, traces and the human-gated install.

import std/json
import std/strutils

import ./delegation
import ./wire

const
  graphBuilderAgent* = "graph-builder"
    ## The agent name when the parcel names no slug: a v1 line, or a
    ## caller that did not fill `goal.slug`.
  graphBuilderPrefix* = graphBuilderAgentPrefix
    ## The `--agent` prefix `runWorkerCmd` routes to this worker.

type
  ValidateFn* = proc(graph: JsonNode): JsonNode {.closure.}
    ## Dry-run one graph and answer its report (`{ok, errors}` plus
    ## whatever read-only facts the closure adds). Live code runs the
    ## validator and the skill generator over it; neither writes or
    ## compiles. Tests inject recordings.
  GenerateFn* = proc(task: JsonNode): JsonNode {.closure.}
    ## Author one graph for this parcel and answer the final state:
    ## `graph_json` and `reply`, plus `usage`, `logs`, `facts_to_keep`,
    ## `tool_intents` and `trace_events` when the draft has them. Live
    ## code runs the model over goal/targets/context_curated.

proc taskGraphBuilderModel*(task: JsonNode): string =
  ## The model this turn must run on. The wire's explicit `model` key
  ## (T19) wins, then the parcel's `budget.model` (design §4.1); a
  ## missing, non-string or blank value means "inherit the parent's
  ## model", so an unreadable hint never breaks the turn.
  let top = task.jget("model")
  if top.kind == JString and top.getStr().strip().len > 0:
    return top.getStr().strip()
  let budget = task.jget("budget")
  if budget.kind == JObject:
    let asked = budget.jget("model")
    if asked.kind == JString and asked.getStr().strip().len > 0:
      return asked.getStr().strip()
  ""

proc taskGraphBuilderModel*(line: string): string =
  ## `taskGraphBuilderModel` over the raw stdin line, for the
  ## entrypoint that must know the override before it builds the
  ## generator closure. An unreadable line answers `""` (inherit); the
  ## structural read stays `parseTaskLine`'s.
  try:
    taskGraphBuilderModel(parseJson(line.strip()))
  except CatchableError:
    ""

proc taskGraphBuilderContextCurated*(task: JsonNode): JsonNode =
  ## The parent-curated context the parcel carries: `mem_text`,
  ## `skill_md` and `cards`. Missing or mistyped answers `{}` (inherit
  ## empty), so a hint the worker cannot read never breaks the wire.
  let curated = task.jget("context_curated")
  if curated.kind == JObject: curated else: %*{}

proc taskGraphBuilderContextCurated*(line: string): JsonNode =
  ## `taskGraphBuilderContextCurated` over the raw stdin line. An
  ## unreadable line answers `{}` (inherit empty) instead of raising.
  try:
    taskGraphBuilderContextCurated(parseJson(line.strip()))
  except CatchableError:
    %*{}

proc graphBuilderAgentName*(task: JsonNode): string =
  ## The `agent` stamped on every child line. The slug comes from the
  ## parcel's own `goal.slug`, so the caller's `--agent
  ## graph-builder:<slug>` and the line agree; a v1 line with no goal
  ## falls back to the bare role name.
  let slug = taskGoal(task).jget("slug").getStr().strip()
  if slug.len > 0: graphBuilderPrefix & slug else: graphBuilderAgent

proc graphBuilderError(agent, traceId, turnId, message: string): JsonNode =
  makeChildLine("error", traceId, turnId, agent, 0, %*{"message": message})

proc graphBuilderCost(task: JsonNode, traceId, turnId, agent: string,
    usage: JsonNode): JsonNode =
  ## The worker's tracer is silent, so its spend can only reach the
  ## orchestrator as this line. The task's override wins in the payload,
  ## because the ledger prices what that payload says.
  var payload = copy(usage)
  let override = taskGraphBuilderModel(task)
  if override.len > 0:
    payload["model"] = %override
  makeChildLine("cost", traceId, turnId, agent, 0, payload)

proc runGraphBuilderWorker*(task: JsonNode, validateFn: ValidateFn,
    generateFn: GenerateFn): seq[JsonNode] =
  ## One headless graph-builder turn. `pid` is 0 (the parent stamps the
  ## observed pid on receipt). The generator runs first, then the
  ## validator sees exactly the graph it authored; an empty reply is an
  ## error, because a `done` with no claim would read as success.
  var err = ""
  if not parseTaskLine(task, err):
    return @[graphBuilderError(graphBuilderAgent, "", "",
      "invalid task: " & err)]
  let agent = graphBuilderAgentName(task)
  let traceId = task.jget("trace_id").getStr()
  let turnId = task.jget("turn_id").getStr()
  if generateFn.isNil:
    return @[graphBuilderError(agent, traceId, turnId,
      "graph-builder has no generator")]
  var state: JsonNode
  try:
    state = generateFn(task)
  except CatchableError as exc:
    return @[graphBuilderError(agent, traceId, turnId,
      "graph-builder failed: " & exc.msg)]
  if state.isNil or state.kind != JObject:
    state = %*{}
  let reply = state.jget("reply").getStr()
  let usage = state.jget("usage")
  if reply.strip().len == 0:
    # An empty reply would read as success: say so instead. A call that
    # spent tokens before writing nothing still books them first — the
    # same rule as the plugin worker (S23), so the parent never loses a
    # charge just because the answer was empty.
    if usage.kind == JObject:
      result.add(graphBuilderCost(task, traceId, turnId, agent, usage))
    result.add(graphBuilderError(agent, traceId, turnId,
      "graph-builder answered nothing"))
    return
  let graph = state.jget("graph_json")
  if validateFn.isNil:
    return @[graphBuilderError(agent, traceId, turnId,
      "graph-builder has no validator")]
  var report: JsonNode
  try:
    report = validateFn(graph)
  except CatchableError as exc:
    return @[graphBuilderError(agent, traceId, turnId,
      "graph-builder validation failed: " & exc.msg)]
  if report.isNil:
    report = newJNull()
  result = @[
    makeChildLine("event", traceId, turnId, agent, 0,
      %*{"kind": "node_end", "node": agent, "reply_len": reply.len,
          "graph_nodes": graph.jget("nodes").len}),
  ]
  # No usage in the state means no model call happened: no invented
  # charge, the same rule as slice 10.
  if usage.kind == JObject:
    result.add(graphBuilderCost(task, traceId, turnId, agent, usage))
  result.add(makeChildLine("done", traceId, turnId, agent, 0,
    makeGraphBuilderPayload(reply, graph, report,
      state.jget("facts_to_keep"), state.jget("tool_intents"),
      state.jget("trace_events"), usage, state.jget("logs"))))
