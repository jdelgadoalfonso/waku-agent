## T3 (delegated-turn-visibility): brief's spend and tool calls ride
## the same child lines as gather/plugin. Pure and offline here —
## injected fakes only; the live loop seam (`briefWorkerState` in
## `waku.nim`) is pinned in the second suite below with a scripted
## client.

import std/json
import std/os
import std/strutils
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

  test "tool events ride sanitized, args and output never cross":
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
    assert t1.len == 4
    assert t1["kind"].getStr() == "tool"
    assert t1["tool"].getStr() == "echo"
    assert t1["duration_ms"].getInt() == 42
    assert t1["ok"].getBool() == true
    assert not t1.hasKey("args")
    assert not t1.hasKey("output")
    # No `ok` of its own: derived from the output's failure shape.
    assert lines[2]["payload"]["ok"].getBool() == false
    assert not lines[2]["payload"].hasKey("output")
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
    assert ev.len == 3
    assert ev["tool"].getStr() == "echo"
    assert ev["duration_ms"].kind == JInt
    assert ev["ok"].getBool() == false
    assert not ev.hasKey("args")
    assert not ev.hasKey("output")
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
    assert ev.len == 3
    assert ev["tool"].getStr() == "search_web"
    assert ev["duration_ms"].kind == JInt
    assert ev["ok"].getBool() == true
    assert not ev.hasKey("args")
    assert not ev.hasKey("output")
    # The bound subset, sourced from this app's settings (gmail off).
    assert w.tools.hasTool("search_web")
    assert w.tools.hasTool("fetch_url")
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
