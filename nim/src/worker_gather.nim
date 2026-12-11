## Worker gather — lot 1 T1.4: gather as a headless worker turn.
##
## Pure turn logic for `waku --role worker --agent gather`. The live
## entrypoint (stdin read, `buildWorkerApp`, `runGather`, stdout write)
## stays in `waku.nim` so this module and its tests stay offline:
## inject `GatherFn`, get back the exact child lines to emit.
##
## - valid task -> `event` (digest ready), one sanitized `event` per
##   graph step and tool event the state carries (T3), a `cost` line
##   when the synthesis reported token counts (slice 10), then `done`
##   (reply plus an empty `draft_path`: the worker writes nothing, the
##   parent files)
## - invalid task or gather raising -> single `error`, never raises
##
## T19: a task line may name the model the worker must run on. The
## override is read here (`taskLineModel`, or `taskModel` on a parsed
## line) and the `cost` line names it, because the ledger prices what
## that payload says.
##
## T21-D: a task line may carry a read-only memory snapshot in
## `context`. The worker reads it back here (`taskLineContext`) and
## uses it as its memory scan without opening a store.

import std/json
import std/strutils

import ./delegation
import ./observe
import ./wire

proc sanitizeNodeStep*(ev: JsonNode): JsonNode =
  ## The one allowlist a worker step may cross with: `{node, ms, error}`
  ## and nothing else. An engine `node_end` also carries `workflow` and
  ## the merged `keys`, and a node may attach state or output of its
  ## own — every extra key is dropped here, never copied, so this
  ## builder is the privacy boundary T3 pins. Total: a missing or
  ## misshapen event reads as an unnamed step, never a raise. `ms`
  ## keeps ints (the engine's shape) and reads floats as ints; anything
  ## else, and an empty error, reads null.
  if ev.isNil or ev.kind != JObject:
    return %*{"node": "", "ms": newJNull(), "error": newJNull()}
  let msRaw = ev.jget("ms")
  let errRaw = ev.jget("error")
  result = newJObject()
  result["node"] = %ev.jget("node").getStr()
  result["ms"] = if msRaw.kind == JInt: copy(msRaw)
                 elif msRaw.kind == JFloat: %int(msRaw.getFloat())
                 else: newJNull()
  result["error"] = if errRaw.kind == JString and
      errRaw.getStr().len > 0: %errRaw.getStr()
                    else: newJNull()

const outputExcerptRunes* = 4000
  ## The most runes of a tool output that may cross in a sanitized
  ## event (B4): enough for the grounded-numbers judge to find the
  ## figures a reply cites, bounded so a huge body stays out.
  ## Raised from 1000 (B4 follow-up): figures deep inside a worker
  ## body sat beyond the old cap where the judge could not see them.

proc outputExcerptAndTruncated*(text: string): tuple[text: string,
    truncated: bool] =
  ## `text` capped at `outputExcerptRunes` RUNES, cut on a rune
  ## boundary, plus whether the source held MORE runes than the
  ## cap (`truncated` — the caller marks it `output_truncated` so
  ## the judge knows evidence may sit beyond the excerpt). The
  ## walk steps by UTF-8 sequence length, so a multi-byte
  ## character at the cap is kept whole or not at all, never
  ## split. An incomplete trailing sequence is dropped and does
  ## not count as a further rune.
  var runes = 0
  var i = 0
  var truncated = false
  while i < text.len:
    let b = text[i].ord
    var step = 1
    if b >= 0xF0: step = 4
    elif b >= 0xE0: step = 3
    elif b >= 0xC0: step = 2
    if i + step > text.len:
      break
    if runes >= outputExcerptRunes:
      truncated = true
      break
    i += step
    inc runes
  (text[0 ..< i], truncated)

proc outputExcerpt*(text: string): string =
  ## The capped text alone (`outputExcerptAndTruncated` without
  ## the flag) — kept for callers that only need the excerpt.
  outputExcerptAndTruncated(text).text

proc sanitizeToolEvent*(ev: JsonNode): JsonNode =
  ## The one allowlist a worker tool call may cross with:
  ## `{tool, duration_ms, ok}` — plus, when the source carried a
  ## string `output`, that output capped at 4000 runes as an
  ## excerpt (`outputExcerptAndTruncated`); when the source held
  ## more runes than the cap the event also carries
  ## `output_truncated: true`, and an already-flagged source
  ## keeps its flag on re-sanitization even though the capped
  ## text no longer exceeds the cap. Never args, never a
  ## summary, no other key. The excerpt is the judge's evidence (B4): the
  ## trace already stores whole main-loop outputs, so a bounded
  ## worker excerpt keeps the same posture through the parent.
  ## `ok` is the one field read from the event's own words: an
  ## explicit bool wins (an already-sanitized entry), otherwise it
  ## is derived from the output with `observe.outcome` — the full
  ## output is read only to judge it; only the excerpt crosses.
  ## A tool event with no duration reads null, never an invented 0.
  ## A source with no string output keeps the exact three-key shape.
  if ev.isNil or ev.kind != JObject:
    return %*{"tool": "", "duration_ms": newJNull(), "ok": true}
  let dur = ev.jget("duration_ms")
  let okRaw = ev.jget("ok")
  let outRaw = ev.jget("output")
  result = newJObject()
  result["tool"] = %ev.jget("tool").getStr()
  result["duration_ms"] = if dur.kind == JInt: copy(dur)
                          elif dur.kind == JFloat: %int(dur.getFloat())
                          else: newJNull()
  result["ok"] = if okRaw.kind == JBool: copy(okRaw)
                 else: %outcome(outRaw.getStr()).ok
  if outRaw.kind == JString:
    let (excerpt, truncated) = outputExcerptAndTruncated(
      outRaw.getStr())
    result["output"] = %excerpt
    let srcFlag = ev.jget("output_truncated")
    if truncated or (srcFlag.kind == JBool and srcFlag.getBool()):
      result["output_truncated"] = %true

proc stepChildLines*(steps: JsonNode, agent, traceId,
    turnId: string): seq[JsonNode] =
  ## One sanitized `node_end` child line per step, in the order the
  ## state carries them (visit order). A missing key, a non-array, a
  ## nil failure payload and non-object entries all read as no lines:
  ## internals are evidence for the trace, never a reason a worker
  ## turn fails. The parent re-emits each line stamped by agent, so
  ## the waterfall draws the step under its worker.
  if steps.isNil or steps.kind != JArray:
    return
  for entry in steps:
    if entry.kind != JObject:
      continue
    var payload = sanitizeNodeStep(entry)
    payload["kind"] = %"node_end"
    result.add(makeChildLine("event", traceId, turnId, agent, 0, payload))

proc toolChildLines*(events: JsonNode, agent, traceId,
    turnId: string): seq[JsonNode] =
  ## One sanitized `tool` child line per tool event, in order — the
  ## same never-fails rule as `stepChildLines`. The payload kind is
  ## `tool`, so the parent's trace mapping lands it as a tool row
  ## stamped by agent; the row carries no args because the sanitizer
  ## never copies them, and a string output only as the capped
  ## excerpt (B4).
  if events.isNil or events.kind != JArray:
    return
  for entry in events:
    if entry.kind != JObject:
      continue
    var payload = sanitizeToolEvent(entry)
    payload["kind"] = %"tool"
    result.add(makeChildLine("event", traceId, turnId, agent, 0, payload))

type
  GatherFn* = proc(): JsonNode {.closure.}
    ## Run one gather and return its final state (`digest`,
    ## `draft_path`, and — slice 10 — `usage` when the synthesis
    ## reported token counts). Tests inject recordings; live code
    ## passes a closure over `runGather`. T3: the state may also carry
    ## `steps` (sanitized engine node timings) and `tool_events`
    ## (sanitized tool calls); both ride as child lines before `done`,
    ## and both are re-sanitized here whatever the state claims.

proc taskModel(task: JsonNode): string =
  ## The model override a task line names (T19), `""` when it names
  ## none. Missing key, non-string value and blank string all mean
  ## "inherit the parent's model": a hint the worker cannot read must
  ## never break the wire, and `workerChildLines` already answers the
  ## structural errors with the one `error` line this turn gets.
  let asked = task.jget("model")
  if asked.kind == JString: asked.getStr().strip() else: ""

proc taskLineModel*(line: string): string =
  ## `taskModel` over the raw stdin line, for the entrypoint that must
  ## know the override before it can build the gather closure — so
  ## `runWorkerCmd` never re-implements the parse. An unreadable line
  ## answers `""` (inherit) instead of raising; the structural read
  ## stays `workerChildLines`'s, and it still answers the one `error`
  ## line that turn gets.
  var task: JsonNode
  try:
    task = parseJson(line.strip())
  except CatchableError:
    return ""
  taskModel(task)

proc taskContext*(task: JsonNode): string =
  ## The read-only memory snapshot a task line names (T21-D), `""` when
  ## it names none. Missing key, non-string value and blank string all
  ## mean inherit (empty): a hint the worker cannot read must never
  ## break the wire, and the structural read stays `workerChildLines`'s.
  let asked = task.jget("context")
  if asked.kind == JString and asked.getStr().strip().len > 0:
    return asked.getStr()
  return ""

proc taskLineContext*(line: string): string =
  ## `taskContext` over the raw stdin line, for the entrypoint that must
  ## know the snapshot before it can build the gather closure. An
  ## unreadable line answers `""` (inherit) instead of raising.
  var task: JsonNode
  try:
    task = parseJson(line.strip())
  except CatchableError:
    return ""
  taskContext(task)

proc runGatherWorker*(task: JsonNode, gather: GatherFn): seq[JsonNode] =
  ## One headless gather turn. `agent` is always "gather", `pid` is 0
  ## (the parent stamps the observed pid on receipt).
  var err = ""
  if not parseTaskLine(task, err):
    return @[makeChildLine("error", "", "", "gather", 0,
      %*{"message": "invalid task: " & err})]
  let traceId = task.jget("trace_id").getStr()
  let turnId = task.jget("turn_id").getStr()
  var state: JsonNode
  try:
    state = gather()
  except CatchableError as exc:
    return @[makeChildLine("error", traceId, turnId, "gather", 0,
      %*{"message": "gather failed: " & exc.msg})]
  let digest = state.jget("digest").getStr()
  let draft = state.jget("draft_path").getStr()
  result = @[
    makeChildLine("event", traceId, turnId, "gather", 0,
      %*{"kind": "node_end", "node": "gather",
          "digest_len": digest.len}),
  ]
  # T3: the graph's own node timings, one sanitized line per step in
  # visit order, then any tool events — all before `done`, and absent
  # state keys keep today's exact sequence byte for byte.
  result &= stepChildLines(state.jget("steps"), "gather", traceId, turnId)
  result &= toolChildLines(state.jget("tool_events"), "gather",
    traceId, turnId)
  # Slice 10: the worker's tracer is silent, so its synthesis spend can
  # only reach the orchestrator as this line — before `done`, with the
  # task's ids, so the parent books it against the same turn. No usage
  # in the state means no model call happened: no invented charge.
  # T19: the payload names the model the ledger will price it with, so
  # the task line's override wins over whatever the state reports. Live
  # code cannot disagree — the same string reached the synth that wrote
  # this usage — and a state that reports none still gets named.
  let usage = state.jget("usage")
  if usage.kind == JObject:
    var payload = copy(usage)
    let override = taskModel(task)
    if override.len > 0:
      payload["model"] = %override
    result.add(makeChildLine("cost", traceId, turnId, "gather", 0,
      payload))
  result.add(makeChildLine("done", traceId, turnId, "gather", 0,
    %*{"reply": digest, "draft_path": draft}))
