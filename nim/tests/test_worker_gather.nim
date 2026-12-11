## T1.4 RED: gather as a headless worker turn.

import std/json
import std/os
import std/strutils
import std/times
import std/unicode
import std/unittest

import ../src/app
import ../src/delegation
import ../src/waku
import ../src/worker_gather

suite "worker gather T1.4":

  test "valid task runs gather and emits done":
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "briefing ok", "draft_path": "outbox/brief.md"}
    let lines = runGatherWorker(task, fake)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["type"].getStr() == "done"

  test "slice 10: the synth usage rides one cost line before done":
    # The worker's own tracer is silent, so the orchestrator can only
    # learn what the gather synthesis cost from this line. It must carry
    # the task's ids (the parent stamps the observed pid on receipt).
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "briefing ok", "draft_path": "",
         "usage": {"kind": "gather", "model": "m", "in": 7, "out": 3}}
    let lines = runGatherWorker(task, fake)
    assert lines.len == 3
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["type"].getStr() == "cost"
    assert lines[1]["trace_id"].getStr() == "t_1"
    assert lines[1]["turn_id"].getStr() == "t_2"
    assert lines[1]["agent"].getStr() == "gather"
    assert lines[1]["payload"]["in"].getInt() == 7
    assert lines[1]["payload"]["out"].getInt() == 3
    assert lines[1]["payload"]["model"].getStr() == "m"
    assert lines[1]["payload"]["kind"].getStr() == "gather"
    assert lines[2]["type"].getStr() == "done"

  test "slice 10: no synth usage means no cost line":
    # A gather that never reported a usage (an injected fake, a run that
    # failed before the model call) must not invent a charge.
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "briefing ok", "draft_path": ""}
    let lines = runGatherWorker(task, fake)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["type"].getStr() == "done"

  test "T19: the task's model override wins in the cost payload":
    # The parent names the model the worker must run on; the ledger
    # prices what the cost payload says, so the payload says the
    # override even when the gather state reports the app's own model.
    var task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    task["model"] = %"worker-model"
    var state = %*{"digest": "briefing ok", "draft_path": "",
      "usage": {"kind": "gather", "model": "parent-model", "in": 7,
                "out": 3}}
    let fake: GatherFn = proc(): JsonNode {.closure.} = state
    let lines = runGatherWorker(task, fake)
    assert lines.len == 3
    assert lines[1]["type"].getStr() == "cost"
    assert lines[1]["payload"]["model"].getStr() == "worker-model"
    assert lines[1]["payload"]["in"].getInt() == 7
    # the gather's own state is read, never rewritten
    assert state["usage"]["model"].getStr() == "parent-model"

  test "T19: no override keeps the model the gather reported":
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "briefing ok", "draft_path": "",
         "usage": {"kind": "gather", "model": "parent-model", "in": 7,
                   "out": 3}}
    let lines = runGatherWorker(task, fake)
    assert lines[1]["payload"]["model"].getStr() == "parent-model"

  test "T19: taskLineModel reads the line, inherit otherwise":
    # The worker end of `delegateTaskLine`'s optional `model` key. A
    # hint it cannot read is no hint: inherit is always the safe answer,
    # and `workerChildLines` still answers the structural errors.
    assert taskLineModel("""{"v":1,"model":"worker-model"}""") ==
      "worker-model"
    assert taskLineModel("""{"v":1}""") == ""
    assert taskLineModel("not json") == ""
    assert taskLineModel("""{"model":7}""") == ""
    assert taskLineModel("""{"model":"  "}""") == ""

  test "invalid task emits a single error line":
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "unreachable"}
    let lines = runGatherWorker(%*{"v": 1}, fake)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"

  test "gather exception emits error not raise":
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      raise newException(CatchableError, "scan boom")
    let lines = runGatherWorker(task, fake)
    assert lines[^1]["type"].getStr() == "error"

## T21-D (S10): the worker reads `context` without opening a store.
## A hint it cannot read is no hint: missing, non-string, unreadable,
## and blank all mean inherit (empty), and `workerChildLines` still
## answers the structural errors.

suite "worker gather T21-D memory context":

  test "taskLineContext reads the line, inherit otherwise":
    assert taskLineContext("{\"v\":1,\"context\":\"memory here\"}") ==
      "memory here"
    assert taskLineContext("{\"v\":1}") == ""
    assert taskLineContext("not json") == ""
    assert taskLineContext("{\"context\":7}") == ""
    assert taskLineContext("{\"context\":\"  \"}") == ""

  test "taskContext mirrors taskLineContext over a parsed line":
    assert taskContext(%*{"context": "memory here"}) == "memory here"
    assert taskContext(%*{"v": 1}) == ""
    assert taskContext(%*{"context": 7}) == ""

## T3 (delegated-turn-visibility): the gather graph's own node timings
## ride sanitized child lines. The allowlist is {node, ms, error} only:
## a state step carrying the engine's `keys`/`workflow`, a state blob,
## args or output must emit none of them. Order: the synthesized
## whole-turn line stays first (its pins above), then one node_end
## line per step in visit order, then tool events, then cost, done.

suite "T3 gather worker internals":

  test "state steps ride sanitized node_end lines, poison dropped":
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "briefing ok", "draft_path": "",
         "steps": [
           {"node": "scan_github", "ms": 12, "error": newJNull(),
            "keys": ["gh_text"], "workflow": "gather",
            "state": {"digest": "SECRET"}, "args": {"q": 1},
            "output": "SECRET"},
           {"node": "synth", "ms": 5, "error": "model boom",
            "extra": [1, 2]}],
         "usage": {"kind": "gather", "model": "m", "in": 7, "out": 3}}
    let lines = runGatherWorker(task, fake)
    assert lines.len == 5
    assert lines[0]["payload"]["node"].getStr() == "gather"
    assert lines[1]["type"].getStr() == "event"
    assert lines[1]["agent"].getStr() == "gather"
    assert lines[1]["trace_id"].getStr() == "t_1"
    assert lines[1]["turn_id"].getStr() == "t_2"
    let p1 = lines[1]["payload"]
    assert p1.len == 4
    assert p1["kind"].getStr() == "node_end"
    assert p1["node"].getStr() == "scan_github"
    assert p1["ms"].getInt() == 12
    assert p1["error"].kind == JNull
    assert not p1.hasKey("keys")
    assert not p1.hasKey("workflow")
    assert not p1.hasKey("state")
    assert not p1.hasKey("args")
    assert not p1.hasKey("output")
    let p2 = lines[2]["payload"]
    assert p2["node"].getStr() == "synth"
    assert p2["error"].getStr() == "model boom"
    assert not p2.hasKey("extra")
    assert lines[3]["type"].getStr() == "cost"
    assert lines[4]["type"].getStr() == "done"

  test "empty steps and tool_events keep today's exact sequence":
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "briefing ok", "draft_path": "",
         "steps": [], "tool_events": []}
    let lines = runGatherWorker(task, fake)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["type"].getStr() == "done"

  test "tool events ride sanitized before the cost line":
    # No live gather seam emits tool events today (the scans are graph
    # nodes, not loop calls); the state-to-lines half is pinned here so
    # a producer that ever fills the key cannot leak args or output.
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "briefing ok", "draft_path": "",
         "tool_events": [
           {"tool": "echo", "duration_ms": 42, "ok": true,
            "args": {"secret": 1}, "output": "hi", "call_id": "c1"},
           {"tool": "bad", "duration_ms": 3, "output": "Error: boom",
            "args": {}}],
         "usage": {"kind": "gather", "model": "m", "in": 7, "out": 3}}
    let lines = runGatherWorker(task, fake)
    assert lines.len == 5
    let t1 = lines[1]["payload"]
    assert lines[1]["type"].getStr() == "event"
    assert lines[1]["agent"].getStr() == "gather"
    # B4 pin moved: a string output now rides as a capped excerpt
    # (the judge's evidence); args and call_id still never cross.
    assert t1.len == 5
    assert t1["kind"].getStr() == "tool"
    assert t1["tool"].getStr() == "echo"
    assert t1["duration_ms"].getInt() == 42
    assert t1["ok"].getBool() == true
    assert not t1.hasKey("args")
    assert t1["output"].getStr() == "hi"
    assert not t1.hasKey("call_id")
    # No `ok` of its own: derived from the output's failure shape,
    # and the excerpt still rides beside the derived verdict.
    assert lines[2]["payload"]["ok"].getBool() == false
    assert lines[2]["payload"]["output"].getStr() == "Error: boom"
    assert lines[3]["type"].getStr() == "cost"
    assert lines[4]["type"].getStr() == "done"

  test "a tool event without a duration reads null, never invented":
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let fake: GatherFn = proc(): JsonNode {.closure.} =
      %*{"digest": "briefing ok", "draft_path": "",
         "tool_events": [{"tool": "echo", "ok": false}]}
    let lines = runGatherWorker(task, fake)
    assert lines.len == 3
    assert lines[1]["payload"]["duration_ms"].kind == JNull
    assert lines[1]["payload"]["ok"].getBool() == false

## The live seam: `gatherWorkerState` (waku.nim) runs the real gather
## graph under a collecting observer. Scripted synth, temp home, no
## sources configured — the scans answer their honest unavailable
## text (the web scan's live fetch fails soft to text, never a
## raise), and every engine node_end must land in the state carrying
## exactly {node, ms, error}. T2: the web scan is a live producer,
## so its one `search_web` tool event lands sanitized too (its ok
## rides the live fetch's answer form, so only its shape is pinned).

type
  GatherScript = ref object
    items: seq[JsonNode]
    pos: int

suite "T3 gather entrypoint state":

  test "engine steps land sanitized in the state and ride the lines":
    let home = getTempDir() / "waku-gather-t3"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    let today = format(now(), "yyyyMMdd")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:A\nDTSTART:" & today & "T090000\n")
    let settings = Settings(provider: "openai", apiKey: "", model: "m",
      home: home, smallModel: "mini", maxIterations: 10,
      maxTokens: 8192, historyTurns: 12, consolidateEvery: 0)
    let script = GatherScript(items: @[
      %*{"stop_reason": "end_turn", "usage": {"in": 7, "out": 3},
         "content": [{"type": "text", "text": "One meeting."}]}])
    proc create(req: JsonNode): JsonNode {.closure.} =
      result = script.items[script.pos]
      inc script.pos
    let client = LlmClient(create: create, stream: nil)
    var w = newWaku(settings, client)
    w.tracer.silent = true
    let state = gatherWorkerState(w, "", "")
    assert state["digest"].getStr() == "One meeting."
    assert state["steps"].kind == JArray
    assert state["steps"].len >= 2
    var names: seq[string] = @[]
    for entry in state["steps"]:
      assert entry.len == 3
      assert not entry.hasKey("keys")
      assert not entry.hasKey("workflow")
      names.add(entry["node"].getStr())
    assert "scan_calendar" in names
    assert "synthesize" in names
    # T2 (adjusted pin): the live web scan now produces one tool
    # event, so the state carries it sanitized beside the steps.
    assert state["tool_events"].kind == JArray
    assert state["tool_events"].len == 1
    let liveTool = state["tool_events"][0]
    # B4: the excerpt rides only on a succeeded web call, so the
    # live shape keys off its own ok (a failure text carries none).
    assert liveTool.len == (if liveTool["ok"].getBool(): 4 else: 3)
    assert liveTool["tool"].getStr() == "search_web"
    assert liveTool["duration_ms"].kind == JInt
    assert liveTool["duration_ms"].getInt() >= 0
    assert liveTool["ok"].kind == JBool
    if liveTool.hasKey("output"):
      assert liveTool["output"].kind == JString
      assert liveTool["output"].getStr().toRunes.len <= 4000
    # And through the pure half: one node_end line per recorded step,
    # in the same order, then the tool line, before done.
    let task = makeTaskLine("t_1", "t_2", "morning briefing", "", 30000, 8)
    let lines = runGatherWorker(task, proc(): JsonNode = state)
    assert lines.len == 1 + state["steps"].len +
      state["tool_events"].len + 1 + 1
    assert lines[1 + state["steps"].len]["payload"]["tool"].getStr() ==
      "search_web"
    assert lines[0]["payload"]["node"].getStr() == "gather"
    assert lines[1]["payload"]["node"].getStr() ==
      state["steps"][0]["node"].getStr()
    assert lines[^2]["type"].getStr() == "cost"
    assert lines[^1]["type"].getStr() == "done"
    removeDir(home)

## B4 (known-bugs 2026-12-11): the sanitizer carries a bounded
## output excerpt so grounded_numbers has evidence in the trace.
## The cap is 4000 RUNES on a rune boundary (B4 follow-up: raised
## from 1000 so figures deep in worker bodies reach the judge);
## an over-cap source is marked `output_truncated: true`, and a
## source at the cap carries no flag. args and summaries still
## never cross; ok derivation is unchanged (explicit bool wins,
## else outcome(output) read-only).

suite "B4 sanitizeToolEvent output excerpt":

  test "a string output rides capped at 4000 runes + truncated flag, other keys never cross":
    var big = repeat($Rune(0xE1), 4500)
    big.add("SECRET")
    let san = sanitizeToolEvent(%*{"tool": "echo", "duration_ms": 42,
      "ok": true, "args": {"secret": "TOPSECRET"},
      "summary": "SECRET", "output": big})
    assert san.len == 5
    assert san.hasKey("tool") and san.hasKey("duration_ms") and
      san.hasKey("ok") and san.hasKey("output")
    assert san["output_truncated"].kind == JBool
    assert san["output_truncated"].getBool() == true
    assert not san.hasKey("args")
    assert not san.hasKey("summary")
    assert san["ok"].getBool() == true
    let excerpt = san["output"].getStr()
    assert excerpt.toRunes.len == 4000
    assert "SECRET" notin excerpt
    assert "TOPSECRET" notin $san

  test "exactly 4000 runes rides whole with no truncated flag":
    let san = sanitizeToolEvent(%*{"tool": "echo", "duration_ms": 1,
      "ok": true, "output": repeat("a", 4000)})
    assert san.len == 4
    assert san["output"].getStr().toRunes.len == 4000
    assert not san.hasKey("output_truncated")

  test "an already-flagged capped source re-sanitizes keeping the flag":
    let capped = sanitizeToolEvent(%*{"tool": "echo", "duration_ms": 1,
      "ok": true, "output": repeat("a", 4500)})
    assert capped["output_truncated"].getBool() == true
    let again = sanitizeToolEvent(%*{"tool": "echo", "duration_ms": 1,
      "ok": true, "output": capped["output"].getStr(),
      "output_truncated": true})
    assert again["output_truncated"].getBool() == true
    assert again["output"].getStr().toRunes.len == 4000

  test "the cap never splits a UTF-8 sequence at the boundary":
    let rocket = $Rune(0x1F680)
    let text = repeat("a", 3999) & rocket & repeat("b", 10)
    let san = sanitizeToolEvent(%*{"tool": "echo", "duration_ms": 1,
      "ok": true, "output": text})
    let excerpt = san["output"].getStr()
    assert excerpt.toRunes.len == 4000
    assert excerpt.len == 4003  # 3999 ascii bytes + one 4-byte rune
    assert excerpt.endsWith(rocket)
    assert san["output_truncated"].getBool() == true
    assert san["ok"].getBool() == true

  test "no string output keeps exactly the old three keys":
    let bare = sanitizeToolEvent(%*{"tool": "echo", "duration_ms": 1,
      "ok": false})
    assert bare.len == 3
    assert not bare.hasKey("output")
    let nonString = sanitizeToolEvent(%*{"tool": "echo",
      "duration_ms": 1, "ok": true, "output": 7})
    assert nonString.len == 3
    assert not nonString.hasKey("output")
    # A carried empty string is still a string output: it rides empty.
    let empty = sanitizeToolEvent(%*{"tool": "echo", "duration_ms": 1,
      "ok": true, "output": ""})
    assert empty.len == 4
    assert empty["output"].getStr() == ""
    assert not empty.hasKey("output_truncated")

  test "ok derivation is unchanged beside the excerpt":
    # Explicit bool wins over an innocent-looking output.
    let explicit = sanitizeToolEvent(%*{"tool": "echo",
      "duration_ms": 1, "ok": false, "output": "all fine 123"})
    assert explicit["ok"].getBool() == false
    assert explicit["output"].getStr() == "all fine 123"
    # No ok of its own: derived from the output's failure shape.
    let derivedBad = sanitizeToolEvent(%*{"tool": "echo",
      "duration_ms": 1, "output": "Error: boom"})
    assert derivedBad["ok"].getBool() == false
    assert derivedBad["output"].getStr() == "Error: boom"
    let derivedGood = sanitizeToolEvent(%*{"tool": "echo",
      "duration_ms": 1, "output": "plain answer 456"})
    assert derivedGood["ok"].getBool() == true
    assert derivedGood["output"].getStr() == "plain answer 456"
