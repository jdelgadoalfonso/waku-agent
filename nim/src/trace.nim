## Trace — port of `waku/ops/tracing.py`: JSONL, the spend ledger, and OTLP
## spans. Three outputs from the same events (same contract as Python):
##
## 1. JSONL, always on (schema `v: 2`, spec 012): every turn appends
##    lines to `<home>/traces/<date>.jsonl` (`turn_start`, the loop's
##    events, `turn_end`). An `llm` line joins its turn and names its
##    cost; a `tool` line is the redacted v2 record. Records render with `$` (raw UTF-8), exactly like
##    Python's `ensure_ascii=False` — open the file and read.
## 2. The spend ledger `<home>/usage.jsonl`: one line per model call
##    (`{provider, model, kind, in, out}`) rendered with `jsonDumps`
##    (`ensure_ascii=True`), like Python's plain `json.dumps`. The loop
##    and its metered side calls arrive as `llm` events; a delegated
##    worker's synthesis arrives as its flat `cost` child line, because
##    the worker's own tracer is silent (slice 10).
## 3. OTLP spans, when `OTEL_EXPORTER_OTLP_ENDPOINT` names a collector:
##    the same events as a span tree any OTel backend can render. There is
##    no Nim OTel SDK and binding opentelemetry-cpp would break the
##    zero-dependency rule, so `otel.nim` is a hand-rolled exporter on
##    stdlib `httpclient` — one POST per turn, no SDK, no dependency. See
##    `odd/tasks/nim-otel-exporter.md`.
##
## The order inside each method is Python's and is part of the contract:
## the JSONL row is written FIRST and the span second (`event`), and the
## turn flushes after `turn_id` resets (`endTurn`), which is where
## Python's `force_flush` sits.
##
## The observer doubles as a loop Observer: `tracerEvent` goes anywhere an
## Observer goes. `text` (streaming token deltas) is for the live UI, never
## the trace, and never a span (Python returns from `event` before it
## reaches the SDK either).
## The legacy-GBK guard (old Windows releases) is skipped too:
## Linux-first port, documented.
##
## Timestamps match `datetime.now(UTC).isoformat(timespec="milliseconds")`
## byte for byte (`2026-09-29T20:19:36.396+00:00`); the trace filename uses
## the local date, like Python's `strftime('%Y-%m-%d')`.

import std/json
import std/os
import std/strutils
import std/sysrand
import std/times

import ./jsondump
import ./loop
import ./observe
import ./otel
import ./wire

export loop

type
  Tracer* = ref object
    home*: string
    provider*: string
    model*: string
    path*: string  ## today's trace file (fixed at construction, like Python)
    turnId*: string  ## current turn, "" outside one (reset by `endTurn`)
    silent*: bool
      ## A worker process sets this (slice 2b): the orchestrator owns the
      ## turn's JSONL and spend ledger, and a second writer would split
      ## one turn across two files. `event` then writes nothing at all —
      ## no row, no ledger row, no span; the turn markers come from
      ## `turn`/`endTurn`, which a worker never calls.
    servers*: seq[string]
      ## The `mcp.json` server names longest-first (read tolerantly at
      ## construction, like Python): what sorts a tool into `mcp:<server>`.
    otel*: SpanExporter
      ## The OTLP exporter, or nil when no endpoint is configured. Every
      ## call below is nil-safe, so an unconfigured port pays one branch
      ## per event and writes byte-identical JSONL.

proc mintTurnId*(): string =
  ## `t_<16 hex>` like Python's `"t_" + secrets.token_hex(8)`: one id
  ## joins a turn's rows across the trace and the ledger.
  result = "t_"
  for b in urandom(8):
    result.add(int(b).toHex(2).toLowerAscii())

proc utcStamp*(): string =
  ## `datetime.now(UTC).isoformat(timespec="milliseconds")`.
  format(now().utc, "yyyy-MM-dd'T'HH:mm:ss'.'fff'+00:00'")

proc newTracer*(home, provider, model: string,
               otelEndpoint = ""): Tracer =
  ## `otelEndpoint` is `Settings.otelEndpoint` (`OTEL_EXPORTER_OTLP_ENDPOINT`).
  ## It defaults to empty so every caller that does not want spans builds
  ## no exporter and the JSONL contract is untouched; an invalid endpoint is
  ## one stderr line from `newSpanExporter`, never an exception, because
  ## this runs while the agent is starting.
  Tracer(home: home, provider: provider, model: model,
         path: home / "traces" / format(now(), "yyyy-MM-dd") & ".jsonl",
         servers: mcpServerNames(home),
         otel: newSpanExporter(otelEndpoint))

proc appendLine(path, line: string) =
  ## Append one line, fail-open: observability must never crash the host.
  ## A failed `open` used to leave `f` nil and the unchecked
  ## `f.writeLine` segfaulted the process (OCR slice 5 finding, pinned
  ## by test_trace's fail-open suite). Raising instead is not an option:
  ## only the app receipt caller catches a tracer raise, while
  ## `turn`/`endTurn` and the loop's composed notify do not — so a
  ## line that cannot land is dropped and the turn carries on.
  try:
    createDir(parentDir(path))
    var f: File
    if open(f, path, fmAppend):
      try:
        f.writeLine(line)
      finally:
        close(f)
  except CatchableError:
    discard
  except Defect:
    discard

proc writeLine(t: Tracer, line: string) =
  if t.isNil:
    return
  appendLine(t.path, line)

proc writeRecord(t: Tracer, kind: string, ev: JsonNode) =
  ## `{"type": kind, **ev, "ts": now}` — `ts` lands last, like `_write`.
  if t.isNil:
    return
  var rec = %*{"type": kind}
  if ev.kind == JObject:
    for key, value in pairs(ev):
      rec[key] = copy(value)
  rec["ts"] = %utcStamp()
  t.writeLine($rec)

proc usageOf(ev: JsonNode): JsonNode =
  ## The event's token counts: the nested `usage` object when present
  ## (the loop and every `meteredClient` side call), else the event
  ## itself — a delegated worker's `cost` line is flat
  ## (`{kind, model, in, out}`), because the worker has no tracer turn
  ## to nest under.
  let u = ev.jget("usage")
  if u.kind == JObject: u else: ev

proc usageInt(usage: JsonNode, key: string): int =
  ## usage.get(key, 0): missing ledger numbers are 0, like Python.
  let v = usage.jget(key)
  if v.kind == JInt: int(v.getBiggestInt()) else: 0

proc recordUsage(t: Tracer, ev: JsonNode) =
  ## One model call's tokens append to the PERMANENT ledger (never wiped,
  ## unlike traces). Tokens are the ground truth; dollars derive from
  ## pricing, so only tokens + provider/model are stored. Every model
  ## call a turn makes lands here: the loop's own (`kind` "loop"), the
  ## side calls `meteredClient` reports with their own `kind` and
  ## model, and the delegated `cost` line a worker emits for a call
  ## whose silent tracer could not book it (slice 10). Each row carries
  ## the turn's `turn_id`.
  if t.isNil:
    return
  let usage = usageOf(ev)
  let kindNode = ev.jget("kind")
  let modelNode = ev.jget("model")
  let rec = %*{"ts": utcStamp(), "provider": t.provider,
               "model": (if modelNode.kind == JString and
                 modelNode.getStr().len > 0: modelNode.getStr()
                 else: t.model),
               "kind": (if kindNode.kind == JString and
                 kindNode.getStr().len > 0: kindNode.getStr()
                 else: "loop"),
               "turn_id": t.turnId,
               "in": usageInt(usage, "in"),
               "out": usageInt(usage, "out")}
  appendLine(t.home / "usage.jsonl", jsonDumps(rec))

proc stampedEvent(ev: JsonNode, base: JsonNode): JsonNode =
  ## The event's own fields laid over a small base (provider/model), so
  ## the shipped row carries the tracer's stamp and the payload's keys
  ## without mutating the caller's node.
  result = copy(base)
  if ev.kind == JObject:
    for key, value in pairs(ev):
      result[key] = copy(value)

proc event*(t: Tracer, kind: string, ev: JsonNode) =
  ## The Observer: every loop step lands in the trace (and the ledger).
  ## A silent tracer returns first, before the ledger write and the
  ## span, so one writer per turn stays one writer.
  if t.isNil or t.silent:
    return
  if kind == "text":
    return
  var outp = ev
  if kind == "llm":
    t.recordUsage(ev)
    # stamp WHICH brain answered — a trace without the model is half
    # a trace in a multi-model world (shootouts, live switching)
    outp = stampedEvent(ev, %*{"provider": t.provider, "model": t.model})
    # Spec 012: join the call to its turn and say what it cost. The
    # stamp lands after the merge, so it wins — and the ledger above
    # already read the raw event, like Python records usage first.
    outp["turn_id"] = %t.turnId
    outp["cost_usd"] = %llmCost(t.provider, t.model, ev.jget("usage"))
    outp["span"] = %"llm"
    outp["gen_ai.operation.name"] = %"chat"
  elif kind == "cost":
    # Slice 10: the delegated synthesis. The worker's tracer is silent
    # (one writer per turn), so its `cost` child line is the only record
    # of that call and the orchestrator books it here. Evidence that this
    # cannot double count: the normal loop emits trace kind `llm`, booked
    # above, and nothing else emits `cost` — `waku/` has no producer,
    # and the only writer in this port is the delegation mapping. The
    # row is the call's only charge, and the dollars the dashboard reads
    # come from the same pricing tables as every `llm` row.
    t.recordUsage(ev)
    var model = ev.jget("model").getStr()
    if model.len == 0:
      model = t.model
    outp = stampedEvent(ev, %*{"provider": t.provider, "model": model})
    outp["cost_usd"] = %llmCost(t.provider, model, usageOf(ev))
  elif kind == "tool":
    outp = traceRecord(ev, t.turnId, t.servers)
  t.writeRecord(kind, outp)
  # Python builds the span from the STAMPED event too (`event` is
  # reassigned before both `_write` and `start_as_current_span`), and from
  # the event rather than the record, so the span carries provider/model
  # and never `type`/`ts`. `outp` is exactly that payload.
  t.otel.event(kind, outp)

proc turn*(t: Tracer, userMessage: string, sessionId = "",
            skillStamps: seq[string] = @[], decision: JsonNode = nil) =
  ## One run opens with a `turn_start` marker (the root span in Python),
  ## carrying the fresh `turn_id` every row of the turn shares. A silent
  ## tracer (a worker's) returns first and mints nothing — like `event`
  ## above, one writer per turn stays one writer. `sessionId` is a
  ## snapshot, not a tracer field: when non-empty it stamps this
  ## marker only, joining the turn to the chat thread that produced
  ## it (waterfall-chat-reverse T2); when empty the record is exactly
  ## the old shape, and a later session switch can never stale-stamp
  ## a turn opened under the old session. `skillStamps` (S8) rides the
  ## same snapshot way: `"name@bodyhash"` per prompt-loaded skill,
  ## absent when the list is empty. `decision` (S18) rides the same
  ## snapshot way: the resolved `{route, skill, retrieve, source}`
  ## record, absent (nil) on unwired agents.
  if t.isNil or t.silent:
    return
  t.turnId = mintTurnId()
  var rec = %*{"turn_id": t.turnId, "user_message": userMessage}
  if sessionId.len > 0:
    rec["session_id"] = %sessionId
  if skillStamps.len > 0:
    rec["skills"] = %skillStamps
  if not decision.isNil and decision.kind == JObject:
    rec["decision"] = copy(decision)
  t.writeRecord("turn_start", rec)
  # After the row, like Python: `_write` runs before `start_as_current_span`.
  t.otel.turn(userMessage)

proc endTurn*(t: Tracer, reply: string, iterations: int) =
  ## ... and closes with `turn_end` (flushed per turn, so the trace
  ## survives even a killed process). The id resets, like Python. A
  ## silent tracer returns first and books nothing.
  if t.isNil:
    return
  if t.silent:
    t.turnId = ""
    return
  t.writeRecord("turn_end", %*{"turn_id": t.turnId, "reply": reply,
    "iterations": iterations})
  t.turnId = ""
  # Last, which is where Python's `end_turn` puts `force_flush(2000)`: the
  ## spans leave the process with the turn, and a collector that is down
  ## costs one stderr line rather than this turn.
  discard t.otel.endTurn()

proc tracerEvent*(t: Tracer): Observer =
  ## `tracer.event` as a closured Observer for `compose` and the loop.
  result = proc(kind: string, ev: JsonNode) = t.event(kind, ev)

proc compose*(observers: varargs[Observer]): Observer =
  ## Fan one loop event out to several observers (gateway display +
  ## tracer + capture). Nil observers are skipped, like Python's falsy.
  var active: seq[Observer] = @[]
  for o in observers:
    if not o.isNil:
      active.add(o)
  result = proc(kind: string, ev: JsonNode) =
    for o in active:
      o(kind, ev)
