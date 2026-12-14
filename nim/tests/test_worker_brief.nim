## T3 (delegated-turn-visibility): brief's spend and tool calls ride
## the same child lines as gather/plugin. Pure and offline here —
## injected fakes only; the live loop seam (`briefWorkerState` in
## `waku.nim`) is pinned in the second suite below with a scripted
## client.

import std/json
import std/os
import std/strutils
import std/unicode
import std/unittest

import ../src/app
import ../src/delegation
import ../src/tools
import ../src/waku
import ../src/wire
import ../src/worker_brief

suite "T3 brief worker spend and tools":

  test "state usage rides one cost line before done":
    # The brief loop's spend was invisible before T3 (the screenshot's
    # $0.000): the headless state now carries summed loop usage, and
    # this line is how it reaches the parent's ledger — never an `llm`
    # event, which would double-count against cost lines.
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let fake: BriefFn = proc(): JsonNode = %*{"reply": "week ahead",
      "draft_path": "",
      "usage": {"kind": "brief", "model": "m", "in": 11, "out": 4}}
    let lines = runBriefWorker(task, fake)
    assert lines.len == 3
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["type"].getStr() == "cost"
    assert lines[1]["trace_id"].getStr() == "t_a"
    assert lines[1]["turn_id"].getStr() == "t_b"
    assert lines[1]["agent"].getStr() == "brief"
    assert lines[1]["payload"]["kind"].getStr() == "brief"
    assert lines[1]["payload"]["model"].getStr() == "m"
    assert lines[1]["payload"]["in"].getInt() == 11
    assert lines[1]["payload"]["out"].getInt() == 4
    assert lines[2]["type"].getStr() == "done"

  test "no usage means no cost line, today's sequence":
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let fake: BriefFn = proc(): JsonNode = %*{"reply": "week ahead",
      "draft_path": ""}
    let lines = runBriefWorker(task, fake)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["type"].getStr() == "done"

  test "tool events ride sanitized, args never cross, output rides capped":
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let fake: BriefFn = proc(): JsonNode = %*{"reply": "week ahead",
      "draft_path": "",
      "tool_events": [
        {"tool": "echo", "duration_ms": 42, "ok": true,
         "args": {"secret": 1}, "output": "hi"},
        {"tool": "bad", "duration_ms": 3, "output": "Error: boom",
         "args": {}}]}
    let lines = runBriefWorker(task, fake)
    assert lines.len == 4
    assert lines[0]["type"].getStr() == "event"
    let t1 = lines[1]["payload"]
    assert lines[1]["type"].getStr() == "event"
    assert lines[1]["agent"].getStr() == "brief"
    assert lines[1]["trace_id"].getStr() == "t_a"
    assert lines[1]["turn_id"].getStr() == "t_b"
    # B4 pin moved: a string output rides as a capped excerpt;
    # args still never cross.
    assert t1.len == 5
    assert t1["kind"].getStr() == "tool"
    assert t1["tool"].getStr() == "echo"
    assert t1["duration_ms"].getInt() == 42
    assert t1["ok"].getBool() == true
    assert not t1.hasKey("args")
    assert t1["output"].getStr() == "hi"
    # No `ok` of its own: derived from the output's failure shape.
    assert lines[2]["payload"]["ok"].getBool() == false
    assert lines[2]["payload"]["output"].getStr() == "Error: boom"
    assert lines[3]["type"].getStr() == "done"

  test "tools ride before cost, done last":
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let fake: BriefFn = proc(): JsonNode = %*{"reply": "week ahead",
      "draft_path": "",
      "tool_events": [{"tool": "echo", "duration_ms": 1, "ok": true}],
      "usage": {"kind": "brief", "model": "m", "in": 11, "out": 4}}
    let lines = runBriefWorker(task, fake)
    assert lines.len == 4
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["payload"]["kind"].getStr() == "tool"
    assert lines[2]["type"].getStr() == "cost"
    assert lines[3]["type"].getStr() == "done"

## The live seam: `briefWorkerState` (waku.nim) runs this worker's own
## loop under a collecting observer. A scripted client answers one
## tool_use then text; the empty worker registry refuses the call, so
## the recorded tool event reads ok=false — derived, with its args
## and output dropped at the sanitizer.

type
  BriefScript = ref object
    items: seq[JsonNode]
    pos: int

proc briefTestWaku(home: string, script: BriefScript,
    gmail = false): Waku =
  let settings = Settings(provider: "openai", apiKey: "", model: "m",
    home: home, smallModel: "mini", maxIterations: 10, maxTokens: 8192,
    historyTurns: 12, consolidateEvery: 0, gmail: gmail)
  proc create(req: JsonNode): JsonNode {.closure.} =
    result = script.items[script.pos]
    inc script.pos
  let client = LlmClient(create: create, stream: nil)
  result = newWaku(settings, client)
  result.tracer.silent = true

suite "T3 brief entrypoint state":

  test "loop usage sums into state usage; tool calls land sanitized":
    let home = getTempDir() / "waku-brief-t3"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    let script = BriefScript(items: @[
      %*{"stop_reason": "tool_use", "usage": {"in": 3, "out": 7},
         "content": [{"type": "tool_use", "id": "t1", "name": "echo",
                      "input": {"secret": "x"}}]},
      %*{"stop_reason": "end_turn", "usage": {"in": 2, "out": 5},
         "content": [{"type": "text", "text": "week ahead"}]}])
    var w = briefTestWaku(home, script)
    let state = briefWorkerState(w, "worker-model", "")
    assert state["reply"].getStr() == "week ahead"
    assert state["draft_path"].getStr() == ""
    assert state["usage"]["kind"].getStr() == "brief"
    assert state["usage"]["model"].getStr() == "worker-model"
    assert state["usage"]["in"].getInt() == 5
    assert state["usage"]["out"].getInt() == 12
    assert state["tool_events"].kind == JArray
    assert state["tool_events"].len == 1
    let ev = state["tool_events"][0]
    # B4: the loop event's output rides as the capped excerpt.
    assert ev.len == 4
    assert ev["tool"].getStr() == "echo"
    assert ev["duration_ms"].kind == JInt
    assert ev["ok"].getBool() == false
    assert not ev.hasKey("args")
    assert ev["output"].getStr() == "Error: unknown tool 'echo'"
    # And through the pure half: tool line, cost line, done.
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let lines = runBriefWorker(task, proc(): JsonNode = state)
    assert lines.len == 4
    assert lines[1]["payload"]["kind"].getStr() == "tool"
    assert lines[2]["type"].getStr() == "cost"
    assert lines[2]["payload"]["in"].getInt() == 5
    assert lines[3]["type"].getStr() == "done"
    removeDir(home)

  test "no model override keeps the app model in the usage":
    let home = getTempDir() / "waku-brief-t3-inherit"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    let script = BriefScript(items: @[
      %*{"stop_reason": "end_turn", "usage": {"in": 2, "out": 5},
         "content": [{"type": "text", "text": "week ahead"}]}])
    var w = briefTestWaku(home, script)
    let state = briefWorkerState(w, "", "")
    assert state["usage"]["model"].getStr() == "m"
    assert state["usage"]["in"].getInt() == 2
    assert state.jget("tool_events").kind != JArray
    removeDir(home)

## worker-live-tools T3: the brief worker binds the read-only subset
## (search_web + fetch_url, plus the gmail read pair when enabled)
## before responding, so its loop calls run live and land as
## sanitized tool events — the producer the T3 visibility slice
## left as an honest empty registry.

proc briefStubFetch(url, meth, body, agent: string): tuple[ok: bool,
    text: string] =
  (true, """{"results": [{"title": "StubTitle", "content": "stub snippet",
    "url": "https://t.example"}]}""")

suite "T3 brief live subset":

  test "search_web runs live: stub answer reaches the turn, event sanitized":
    let home = getTempDir() / "waku-brief-live"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    var calls = 0
    var toolText = ""
    proc create(req: JsonNode): JsonNode {.closure.} =
      inc calls
      if calls == 1:
        result = %*{"stop_reason": "tool_use", "usage": {"in": 3, "out": 7},
          "content": [{"type": "tool_use", "id": "t1", "name": "search_web",
                       "input": {"query": "nim"}}]}
      else:
        for m in req["messages"]:
          let content = m.jget("content")
          if content.kind == JArray:
            for b in content:
              if b.jget("type").getStr() == "tool_result":
                toolText = b.jget("content").getStr()
        result = %*{"stop_reason": "end_turn", "usage": {"in": 2, "out": 5},
          "content": [{"type": "text", "text": "briefed"}]}
    let settings = Settings(provider: "openai", apiKey: "", model: "m",
      home: home, smallModel: "mini", maxIterations: 10, maxTokens: 8192,
      historyTurns: 12, consolidateEvery: 0)
    var w = newWaku(settings, LlmClient(create: create, stream: nil))
    w.tracer.silent = true
    putEnv("TAVILY_API_KEY", "test-key")
    let state = briefWorkerState(w, "", "", briefStubFetch)
    delEnv("TAVILY_API_KEY")
    # The stub fetch's answer flowed back into the loop as the
    # tool result of the second model call.
    assert "StubTitle" in toolText
    assert state["reply"].getStr() == "briefed"
    assert state["tool_events"].len == 1
    let ev = state["tool_events"][0]
    # B4: the live result text rides as the capped excerpt.
    assert ev.len == 4
    assert ev["tool"].getStr() == "search_web"
    assert ev["duration_ms"].kind == JInt
    assert ev["ok"].getBool() == true
    assert not ev.hasKey("args")
    assert "StubTitle" in ev["output"].getStr()
    # The bound subset, sourced from this app's settings (gmail off;
    # fetch_url off too — OCR slice 10 gates it on experimental,
    # which this settings snapshot does not set).
    assert w.tools.hasTool("search_web")
    assert not w.tools.hasTool("fetch_url")
    assert not w.tools.hasTool("gmail_search")
    assert not w.tools.hasTool("create_event")
    removeDir(home)

  test "gmail_search is an honest unknown tool when gmail is off":
    let home = getTempDir() / "waku-brief-live-nogmail"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    let script = BriefScript(items: @[
      %*{"stop_reason": "tool_use", "usage": {"in": 3, "out": 7},
         "content": [{"type": "tool_use", "id": "t1", "name": "gmail_search",
                      "input": {"query": "nim"}}]},
      %*{"stop_reason": "end_turn", "usage": {"in": 2, "out": 5},
         "content": [{"type": "text", "text": "week ahead"}]}])
    var w = briefTestWaku(home, script)
    let state = briefWorkerState(w, "", "", briefStubFetch)
    assert state["reply"].getStr() == "week ahead"
    assert state["tool_events"].len == 1
    let ev = state["tool_events"][0]
    assert ev["tool"].getStr() == "gmail_search"
    assert ev["ok"].getBool() == false
    assert not w.tools.hasTool("gmail_search")
    removeDir(home)

  test "gmail on binds the read pair and never gmail_send":
    let home = getTempDir() / "waku-brief-live-gmail"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    let script = BriefScript(items: @[
      %*{"stop_reason": "end_turn", "usage": {"in": 2, "out": 5},
         "content": [{"type": "text", "text": "week ahead"}]}])
    var w = briefTestWaku(home, script, gmail = true)
    discard briefWorkerState(w, "", "", briefStubFetch)
    assert w.tools.hasTool("gmail_search")
    assert w.tools.hasTool("gmail_read")
    assert not w.tools.hasTool("gmail_send")
    removeDir(home)

## B5+B6 (known-bugs 2026-12-11): one transient provider error
## must not kill the brief worker. `briefWorkerState` retries
## respond ONCE when the failure recorded no llm usage and no tool
## event; a failure after spending raises the partial channel so
## the runner books tool line, cost line, then the error line.

suite "B5/B6 brief retry and partial booking":

  test "raises before any llm/tool: retried once, succeeds, one final state":
    let home = getTempDir() / "waku-brief-retry"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    var calls = 0
    proc create(req: JsonNode): JsonNode {.closure.} =
      inc calls
      if calls == 1:
        raise newException(CatchableError, "Provider returned error")
      result = %*{"stop_reason": "end_turn", "usage": {"in": 2, "out": 5},
        "content": [{"type": "text", "text": "week ahead"}]}
    let settings = Settings(provider: "openai", apiKey: "", model: "m",
      home: home, smallModel: "mini", maxIterations: 10, maxTokens: 8192,
      historyTurns: 12, consolidateEvery: 0)
    var w = newWaku(settings, LlmClient(create: create, stream: nil))
    w.tracer.silent = true
    let state = briefWorkerState(w, "", "")
    assert calls == 2  # the transient error, then exactly one retry
    assert state["reply"].getStr() == "week ahead"
    assert state["usage"]["in"].getInt() == 2
    assert state["usage"]["out"].getInt() == 5
    assert state.jget("tool_events").kind != JArray
    removeDir(home)

  test "raises after a tool event and usage: no retry, partial books in order":
    let home = getTempDir() / "waku-brief-partial"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    var calls = 0
    proc create(req: JsonNode): JsonNode {.closure.} =
      inc calls
      if calls == 1:
        result = %*{"stop_reason": "tool_use", "usage": {"in": 3, "out": 7},
          "content": [{"type": "tool_use", "id": "t1", "name": "echo",
                       "input": {"secret": "x"}}]}
      else:
        raise newException(CatchableError, "Provider returned error")
    let settings = Settings(provider: "openai", apiKey: "", model: "m",
      home: home, smallModel: "mini", maxIterations: 10, maxTokens: 8192,
      historyTurns: 12, consolidateEvery: 0)
    var w = newWaku(settings, LlmClient(create: create, stream: nil))
    w.tracer.silent = true
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let lines = runBriefWorker(task,
      proc(): JsonNode = briefWorkerState(w, "", "", briefStubFetch))
    assert calls == 2  # spent already: no retry
    assert lines.len == 3
    assert lines[0]["type"].getStr() == "event"
    assert lines[0]["payload"]["kind"].getStr() == "tool"
    assert lines[0]["payload"]["tool"].getStr() == "echo"
    assert lines[0]["payload"]["ok"].getBool() == false
    assert lines[0]["payload"]["output"].getStr() ==
      "Error: unknown tool 'echo'"
    assert lines[1]["type"].getStr() == "cost"
    assert lines[1]["payload"]["in"].getInt() == 3
    assert lines[1]["payload"]["out"].getInt() == 7
    assert lines[2]["type"].getStr() == "error"
    assert lines[2]["payload"]["message"].getStr() ==
      "brief failed: Provider returned error"
    removeDir(home)

  test "raises twice with nothing recorded: one retry, single error line":
    let home = getTempDir() / "waku-brief-twice"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    var calls = 0
    proc create(req: JsonNode): JsonNode {.closure.} =
      inc calls
      raise newException(CatchableError, "Provider returned error")
    let settings = Settings(provider: "openai", apiKey: "", model: "m",
      home: home, smallModel: "mini", maxIterations: 10, maxTokens: 8192,
      historyTurns: 12, consolidateEvery: 0)
    var w = newWaku(settings, LlmClient(create: create, stream: nil))
    w.tracer.silent = true
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let lines = runBriefWorker(task,
      proc(): JsonNode = briefWorkerState(w, "", "", briefStubFetch))
    assert calls == 2  # first attempt plus the one retry, no more
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert lines[0]["payload"]["message"].getStr() ==
      "brief failed: Provider returned error"
    removeDir(home)

  test "retry spends then raises: partials are the second attempt's":
    let home = getTempDir() / "waku-brief-retry-partial"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    var calls = 0
    proc create(req: JsonNode): JsonNode {.closure.} =
      inc calls
      if calls == 1:
        raise newException(CatchableError, "Provider returned error")
      elif calls == 2:
        result = %*{"stop_reason": "tool_use", "usage": {"in": 4, "out": 6},
          "content": [{"type": "tool_use", "id": "t1", "name": "echo",
                       "input": {"secret": "x"}}]}
      else:
        raise newException(CatchableError, "Provider returned error")
    let settings = Settings(provider: "openai", apiKey: "", model: "m",
      home: home, smallModel: "mini", maxIterations: 10, maxTokens: 8192,
      historyTurns: 12, consolidateEvery: 0)
    var w = newWaku(settings, LlmClient(create: create, stream: nil))
    w.tracer.silent = true
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let lines = runBriefWorker(task,
      proc(): JsonNode = briefWorkerState(w, "", "", briefStubFetch))
    assert calls == 3  # failed first attempt, then the retry's two calls
    assert lines.len == 3
    assert lines[0]["payload"]["kind"].getStr() == "tool"
    assert lines[1]["type"].getStr() == "cost"
    assert lines[1]["payload"]["in"].getInt() == 4
    assert lines[1]["payload"]["out"].getInt() == 6
    assert lines[2]["type"].getStr() == "error"
    removeDir(home)

  test "excerpt poison: args and beyond-cap output never appear whole":
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let big = repeat($Rune(0xE1), 4500)
    let fake: BriefFn = proc(): JsonNode = %*{"reply": "week ahead",
      "draft_path": "",
      "tool_events": [
        {"tool": "echo", "duration_ms": 1, "ok": true,
         "args": {"secret": "TOPSECRET"}, "output": big & "SECRET"}]}
    let lines = runBriefWorker(task, fake)
    assert lines.len == 3
    let payload = lines[1]["payload"]
    assert payload["output"].getStr().toRunes.len == 4000
    assert payload["output_truncated"].getBool()
    assert "SECRET" notin $payload
    assert "TOPSECRET" notin $payload
    assert big notin $payload

  test "BriefFailed with partials books tool, cost, error in that order":
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    var err = newException(BriefFailed, "partial boom")
    err.usage = %*{"kind": "brief", "model": "m", "in": 9, "out": 4}
    err.toolEvents = %*[{"tool": "echo", "duration_ms": 2, "ok": false,
      "args": {"secret": 1},
      "output": repeat($Rune(0xE1), 4500) & "SECRET"}]
    let boom: BriefFn = proc(): JsonNode = raise err
    let lines = runBriefWorker(task, boom)
    assert lines.len == 3
    assert lines[0]["type"].getStr() == "event"
    assert lines[0]["payload"]["kind"].getStr() == "tool"
    assert not lines[0]["payload"].hasKey("args")
    assert lines[0]["payload"]["output"].getStr().toRunes.len == 4000
    assert lines[0]["payload"]["output_truncated"].getBool()
    assert "SECRET" notin $lines[0]["payload"]
    assert lines[1]["type"].getStr() == "cost"
    assert lines[1]["payload"]["in"].getInt() == 9
    assert lines[2]["type"].getStr() == "error"
    assert lines[2]["payload"]["message"].getStr() ==
      "brief failed: partial boom"

  test "a bare BriefFailed still answers one error line, no invented charge":
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let boom: BriefFn = proc(): JsonNode =
      raise newException(BriefFailed, "bare boom")
    let lines = runBriefWorker(task, boom)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert lines[0]["payload"]["message"].getStr() ==
      "brief failed: bare boom"
