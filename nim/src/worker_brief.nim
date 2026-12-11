## Worker brief — T3: the morning briefing as a headless worker turn.
##
## Pure turn logic for `waku --role worker --agent brief`, mirroring
## `worker_gather.nim`. The live entrypoint (stdin read,
## `buildWorkerApp`, `runBriefHeadless`, stdout write) stays in
## `waku.nim` so this module and its tests stay offline: inject
## `BriefFn`, get back the exact child lines to emit.
##
## - valid task -> `event` (briefing ready), one sanitized `event`
##   per tool event the state carries (T3), a `cost` line when the
##   state carries summed loop usage, then `done` (reply plus an
##   empty `draft_path`: the worker writes nothing, the parent files)
## - invalid task or brief raising -> single `error`, never raises
##
## T3: the loop's spend books exactly like gather's and plugin's —
## the headless state carries `usage` only when at least one llm call
## reported usage, and absent usage means no model call happened:
## the same no-invented-charge rule as slice 10. The worker never
## forwards `llm` events themselves; the one summed cost line is the
## booking, and forwarding would double-count it.

import std/json

import ./delegation
import ./wire
import ./worker_gather

type
  BriefFn* = proc(): JsonNode {.closure.}
    ## Run one briefing and return its final state (`reply`, an
    ## empty `draft_path`, and — T3 — `usage` when a loop llm call
    ## reported token counts, plus `tool_events` when the loop called
    ## tools). Tests inject recordings; live code passes a closure
    ## over the headless brief run in `waku.nim`. Tool events are
    ## re-sanitized here whatever the state claims.

proc runBriefWorker*(task: JsonNode, brief: BriefFn): seq[JsonNode] =
  ## One headless brief turn. `agent` is always "brief", `pid` is 0
  ## (the parent stamps the observed pid on receipt).
  var err = ""
  if not parseTaskLine(task, err):
    return @[makeChildLine("error", "", "", "brief", 0,
      %*{"message": "invalid task: " & err})]
  let traceId = task.jget("trace_id").getStr()
  let turnId = task.jget("turn_id").getStr()
  var state: JsonNode
  try:
    state = brief()
  except CatchableError as exc:
    return @[makeChildLine("error", traceId, turnId, "brief", 0,
      %*{"message": "brief failed: " & exc.msg})]
  let reply = state.jget("reply").getStr()
  let draft = state.jget("draft_path").getStr()
  result = @[
    makeChildLine("event", traceId, turnId, "brief", 0,
      %*{"kind": "node_end", "node": "brief",
          "reply_len": reply.len}),
  ]
  # T3: the loop's tool calls, sanitized, before `done` — a brief that
  # reached for a tool it does not have shows the attempt instead of
  # leaking call text into the reply unseen.
  result &= toolChildLines(state.jget("tool_events"), "brief", traceId,
    turnId)
  # Slice 10's rule, brief's turn: usage in the state books one cost
  # line before `done`; no usage means no model call reported counts,
  # so no line and no invented charge.
  let usage = state.jget("usage")
  if usage.kind == JObject:
    result.add(makeChildLine("cost", traceId, turnId, "brief", 0,
      copy(usage)))
  result.add(makeChildLine("done", traceId, turnId, "brief", 0,
    %*{"reply": reply, "draft_path": draft}))
