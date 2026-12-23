## Phase 3d tests: the loop against scripted clients. Pure and offline.

import std/json
import std/os
import std/strutils
import std/unittest

import db_connector/db_sqlite

import ../src/calendar
import ../src/db
import ../src/google_auth
import ../src/loop
import ../src/sse
import ../src/tools
import ../src/trim

proc textResp(text: string): JsonNode =
  %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
     "content": [{"type": "text", "text": text}]}

proc toolResp(id, name: string, input: JsonNode): JsonNode =
  %*{"stop_reason": "tool_use", "usage": {"in": 1, "out": 1},
     "content": [{"type": "tool_use", "id": id, "name": name, "input": input}]}

type Script = ref object
  items: seq[JsonNode]
  pos: int
  reqs*: seq[JsonNode]
    ## Every request the client saw, in order — the request-side
    ## pins (tool_choice, the final system) are only legible here.

proc scriptedClient(script: Script): LlmClient =
  ## Play back the scripted responses in order (cursor, never `delete`:
  ## `let`-aliasing a seq element and then deleting its slot dangles the
  ## reference under ORC and corrupts the heap downstream).
  LlmClient(create: proc(req: JsonNode): JsonNode =
    script.reqs.add(copy(req))
    result = script.items[script.pos]
    inc script.pos)

proc echoRegistry(): ToolRegistry =
  var reg: ToolRegistry
  reg.register(Tool(name: "echo", description: "e",
    inputSchema: %*{"type": "object"},
    fn: proc(args: JsonNode): string = "echo:" & args["text"].getStr()))
  reg

suite "phase 3d run_loop":
  test "text-only turn replies in one iteration":
    let script = Script(items: @[textResp("hello")])
    var messages = @[%*{"role": "user", "content": "hi"}]
    var llmEvents: seq[JsonNode] = @[]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      echoRegistry(), 10, 2048,
                      proc(kind: string, ev: JsonNode) =
                        if kind == "llm": llmEvents.add(ev))
    assert res.reply == "hello"
    assert res.iterations == 1
    assert res.toolCalls.len == 0
    assert messages.len == 2
    assert llmEvents.len == 1
    assert llmEvents[0]["stop_reason"].getStr() == "end_turn"

  test "leaked tool-call markup never reaches the reply":
    # Live 2026-12-10: the no-tools brief worker's model emitted its
    # calendar call as raw text; the loop read it as the final reply
    # verbatim and the chat showed </tool_calls> markup over the
    # briefing. The reply seam strips leaked call envelopes.
    let leaked = "Voy a revisar tu calendario.\n</tool_calls>\n<tool_call>\n" &
      "<parameter name=\"time_min\">2026-12-07T00:00:00+00:00</parameter>\n" &
      "</tool_call>\n</tool_calls>\nAquí tienes tu briefing, Jose."
    let script = Script(items: @[textResp(leaked)])
    var messages = @[%*{"role": "user", "content": "brief me"}]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      echoRegistry())
    assert res.reply == "Voy a revisar tu calendario.\n\n" &
      "Aquí tienes tu briefing, Jose."

  test "leaked begin/end tool-call dialect never reaches the reply":
    # Live 2026-12-11: the same no-tools brief worker, another dialect —
    # angle-tag pairs without slashes (section/call/argument begin/end)
    # around a raw `list_events:0` call. The envelope names end in
    # `_begin`, so the exact-name strip cannot see them; the pair pass
    # removes the whole section, outermost first.
    let leaked = "Voy a revisar tu calendario de esta semana.\n" &
      "<tool_calls_section_begin>\n<tool_call_begin>\nlist_events:0\n" &
      "<tool_call_argument_begin>\ntime_min:2026-12-07T00:00:00Z\n" &
      "<tool_call_argument_end>\ntime_max:2026-12-13T23:59:59Z\n" &
      "<tool_call_argument_end>\n<tool_call_end>\n" &
      "<tool_calls_section_end>\nAquí tienes tu briefing, Jose."
    let script = Script(items: @[textResp(leaked)])
    var messages = @[%*{"role": "user", "content": "brief me"}]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      echoRegistry())
    assert res.reply == "Voy a revisar tu calendario de esta semana.\n\n" &
      "Aquí tienes tu briefing, Jose."

  test "llm spans carry prompt fingerprint, reply excerpt and tool call names":
    # S8 bounded capture: hash+len over the exact prompt material (never
    # the body), the iteration's text excerpt when it produced any,
    # and the tool calls it decided, in order.
    let script = Script(items: @[toolResp("t1", "echo", %*{"text": "x"}),
      textResp("done")])
    var messages = @[%*{"role": "user", "content": "go"}]
    var llmEvents: seq[JsonNode] = @[]
    discard runLoop(scriptedClient(script), "m", "sys", messages,
      echoRegistry(), 10, 2048,
      proc(kind: string, ev: JsonNode) =
        if kind == "llm": llmEvents.add(ev))
    assert llmEvents.len == 2
    assert llmEvents[0]["prompt_hash"].getStr().len == 16
    assert llmEvents[0]["prompt_len"].getInt() > 0
    assert llmEvents[0]["tool_calls"][0].getStr() == "echo"
    assert not llmEvents[0].hasKey("reply_excerpt")
    assert llmEvents[1]["reply_excerpt"].getStr() == "done"
    assert not llmEvents[1].hasKey("reply_truncated")
    assert not llmEvents[1].hasKey("tool_calls")

  test "reply excerpts are bounded at 1000 runes":
    var long = ""
    for i in 1 .. 1500:
      long.add('x')
    let script = Script(items: @[textResp(long)])
    var messages = @[%*{"role": "user", "content": "go"}]
    var llmEvents: seq[JsonNode] = @[]
    discard runLoop(scriptedClient(script), "m", "sys", messages,
      echoRegistry(), 10, 2048,
      proc(kind: string, ev: JsonNode) =
        if kind == "llm": llmEvents.add(ev))
    assert llmEvents[0]["reply_excerpt"].getStr().len == 1000
    assert llmEvents[0]["reply_truncated"].getBool() == true

  test "prompt hash is deterministic for identical material":
    proc hashFor(system: string): string =
      let script = Script(items: @[textResp("hi")])
      var messages = @[%*{"role": "user", "content": "go"}]
      var llmEvents: seq[JsonNode] = @[]
      discard runLoop(scriptedClient(script), "m", system, messages,
        echoRegistry(), 10, 2048,
        proc(kind: string, ev: JsonNode) =
          if kind == "llm": llmEvents.add(ev))
      llmEvents[0]["prompt_hash"].getStr()
    assert hashFor("sys") == hashFor("sys")
    assert hashFor("sys") != hashFor("other")

  test "tool turn executes and feeds results back":
    let script = Script(items: @[toolResp("t1", "echo", %*{"text": "x"}), textResp("done")])
    var messages = @[%*{"role": "user", "content": "go"}]
    var toolEvents: seq[JsonNode] = @[]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      echoRegistry(), 10, 2048,
                      proc(kind: string, ev: JsonNode) =
                        if kind == "tool": toolEvents.add(ev))
    assert res.reply == "done"
    assert res.iterations == 2
    assert res.toolCalls.len == 1
    assert res.toolCalls[0]["output"].getStr() == "echo:x"
    assert toolEvents.len == 1
    assert messages.len == 4
    assert messages[2]["content"][0]["type"].getStr() == "tool_result"
    assert messages[2]["content"][0]["tool_use_id"].getStr() == "t1"

  test "unknown tool surfaces as text and the turn continues":
    let script = Script(items: @[toolResp("t1", "nope", %*{}), textResp("ok")])
    var messages = @[%*{"role": "user", "content": "go"}]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      echoRegistry())
    assert res.toolCalls[0]["output"].getStr() == "Error: unknown tool 'nope'"
    assert res.reply == "ok"

  test "iteration limit asks once more, tools off, and answers from it":
    var items: seq[JsonNode] = @[]
    for i in 1 .. 2:
      items.add(toolResp("t" & $i, "echo", %*{"text": "x"}))
    items.add(textResp("From what I gathered: done."))
    let script = Script(items: items)
    var trims = 0
    var messages = @[%*{"role": "user", "content": "go"}]
    var llmEvents: seq[JsonNode] = @[]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      echoRegistry(), 2, 2048,
                      proc(kind: string, ev: JsonNode) =
                        if kind == "llm": llmEvents.add(ev),
                      trim = proc(m: var seq[JsonNode]) = inc trims)
    assert res.reply == "From what I gathered: done."
    assert res.limitReached
    assert res.iterations == 2
    assert res.toolCalls.len == 2
    # the third call is the tools-off final answer, not another loop
    assert script.reqs.len == 3
    let final = script.reqs[2]
    assert final["tool_choice"] == %*{"type": "none"}
    assert final["system"].getStr().endsWith("\n\n" & limitNote)
    assert final["tools"].len == 1
    # trim ran inside the second iteration and once more
    # before the final call, like Python's `_final_answer`
    assert trims == 2
    # the turn's working memory ends with the final answer's text
    assert messages.len == 6
    assert messages[5]["role"].getStr() == "assistant"
    assert messages[5]["content"][0]["text"].getStr() ==
      "From what I gathered: done."
    assert llmEvents.len == 3
    assert llmEvents[2]["kind"].getStr() == "final"
    assert llmEvents[2]["final_answer"].getBool()
    assert llmEvents[2]["iteration"].getInt() == 3

  test "a final call that fails falls back to the honest message":
    var calls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode =
      inc calls
      if calls <= 2:
        toolResp("t" & $calls, "echo", %*{"text": "x"})
      else:
        raise newException(CatchableError, "provider down"))
    var messages = @[%*{"role": "user", "content": "go"}]
    let res = runLoop(client, "m", "sys", messages, echoRegistry(), 2, 2048)
    assert res.reply == iterationLimitReply
    assert res.limitReached
    assert res.iterations == 2
    assert res.toolCalls.len == 2

  test "a final call with no text falls back to the honest message":
    var calls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode =
      inc calls
      if calls <= 2:
        toolResp("t" & $calls, "echo", %*{"text": "x"})
      else:
        %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
           "content": []})
    var messages = @[%*{"role": "user", "content": "go"}]
    let res = runLoop(client, "m", "sys", messages, echoRegistry(), 2, 2048)
    assert res.reply == iterationLimitReply
    assert res.limitReached

  test "stream path emits text deltas then assembles":
    var createCalls = 0
    let client = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("fallback"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode =
        onText("Hel")
        onText("lo")
        textResp("Hello"))
    var messages = @[%*{"role": "user", "content": "hi"}]
    var deltas: seq[string] = @[]
    let res = runLoop(client, "m", "sys", messages, echoRegistry(), 10, 2048,
      proc(kind: string, ev: JsonNode) =
        if kind == "text": deltas.add(ev["delta"].getStr()),
      stream = true)
    assert deltas == @["Hel", "lo"]
    assert res.reply == "Hello"
    assert createCalls == 0

  test "stream refusal is not retried, hiccup falls back":
    var createCalls = 0
    var refused: ref LlmRefused
    new(refused)
    refused.msg = "bad key"
    refused.statusCode = 401
    let refClient = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("x"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode =
        raise refused)
    var messages = @[%*{"role": "user", "content": "hi"}]
    try:
      discard runLoop(refClient, "m", "sys", messages, echoRegistry(),
                      10, 2048, nil, true)
      assert false, "must raise"
    except LlmRefused as e:
      assert e.msg == "bad key"
    assert createCalls == 0
    let flaky = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("recovered"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode =
        raise newException(CatchableError, "connection reset"))
    var messages2 = @[%*{"role": "user", "content": "hi"}]
    let res = runLoop(flaky, "m", "sys", messages2, echoRegistry(),
                      10, 2048, nil, true)
    assert res.reply == "recovered"

suite "stream failure after deltas (slice 7)":
  test "catchable failure after a delta surfaces, with no resend":
    var createCalls = 0
    let client = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("resent answer"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode =
        onText("Hel")
        raise newException(CatchableError, "provider blew up mid-stream"))
    var messages = @[%*{"role": "user", "content": "hi"}]
    var deltas: seq[string] = @[]
    try:
      discard runLoop(client, "m", "sys", messages, echoRegistry(), 10, 2048,
        proc(kind: string, ev: JsonNode) =
          if kind == "text": deltas.add(ev["delta"].getStr()),
        stream = true)
      assert false, "must raise"
    except CatchableError as e:
      assert e.msg == "provider blew up mid-stream"
    assert createCalls == 0, "identical request must not be resent"
    assert deltas == @["Hel"]

  test "defect after a delta surfaces, with no resend":
    var createCalls = 0
    var defect: ref RangeDefect
    new(defect)
    defect.msg = "stream defect mid-flight"
    let client = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("resent answer"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode =
        onText("Hel")
        raise defect)
    var messages = @[%*{"role": "user", "content": "hi"}]
    try:
      discard runLoop(client, "m", "sys", messages, echoRegistry(),
                      10, 2048, nil, true)
      assert false, "must raise"
    except RangeDefect as e:
      assert e.msg == "stream defect mid-flight"
    assert createCalls == 0

  test "5xx refusal after a delta surfaces, with no resend":
    var createCalls = 0
    var refused: ref LlmRefused
    new(refused)
    refused.msg = "provider melted"
    refused.statusCode = 500
    let client = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("resent answer"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode =
        onText("Hel")
        raise refused)
    var messages = @[%*{"role": "user", "content": "hi"}]
    try:
      discard runLoop(client, "m", "sys", messages, echoRegistry(),
                      10, 2048, nil, true)
      assert false, "must raise"
    except LlmRefused as e:
      assert e.msg == "provider melted"
    assert createCalls == 0

  test "failure before any delta still falls back to one plain call":
    var createCalls = 0
    let client = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("recovered"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode =
        raise newException(CatchableError, "connection reset"))
    var messages = @[%*{"role": "user", "content": "hi"}]
    var deltas: seq[string] = @[]
    let res = runLoop(client, "m", "sys", messages, echoRegistry(), 10, 2048,
      proc(kind: string, ev: JsonNode) =
        if kind == "text": deltas.add(ev["delta"].getStr()),
      stream = true)
    assert res.reply == "recovered"
    assert createCalls == 1
    assert deltas.len == 0

  test "5xx refusal before any delta still falls back":
    var createCalls = 0
    var refused: ref LlmRefused
    new(refused)
    refused.msg = "provider melted"
    refused.statusCode = 503
    let client = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("recovered"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode =
        raise refused)
    var messages = @[%*{"role": "user", "content": "hi"}]
    let res = runLoop(client, "m", "sys", messages, echoRegistry(),
                      10, 2048, nil, true)
    assert res.reply == "recovered"
    assert createCalls == 1

  test "a provider error chunk after deltas stops the loop, no resend":
    var createCalls = 0
    var st: OpenAiSse
    let client = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        inc createCalls
        textResp("resent answer"),
      stream: proc(req: JsonNode, onText: TextFn): JsonNode {.closure.} =
        for chunk in [%*{"choices": [{"delta": {"content": "Hel"}}]},
          %*{"error": {"message": "provider blew up mid-stream"}}]:
          for d in feedOpenAi(st, chunk):
            onText(d)
        return newJNull())
    var messages = @[%*{"role": "user", "content": "hi"}]
    var deltas: seq[string] = @[]
    try:
      discard runLoop(client, "m", "sys", messages, echoRegistry(), 10, 2048,
        proc(kind: string, ev: JsonNode) =
          if kind == "text": deltas.add(ev["delta"].getStr()),
        stream = true)
      assert false, "must raise"
    except CatchableError as e:
      assert e.msg == "provider blew up mid-stream"
    assert createCalls == 0
    assert deltas == @["Hel"]

suite "phase 3d error_text":
  test "refusal message wins, bugs keep their type":
    var refused: ref LlmRefused
    new(refused)
    refused.msg = "Free tier used up."
    refused.statusCode = 403
    assert errorText(refused) == "Free tier used up."
    var silent: ref LlmRefused
    new(silent)
    silent.statusCode = 500
    assert errorText(silent) == "LlmRefused: "
    assert errorText(newException(ValueError, "kaput")) == "ValueError: kaput"

suite "metered side clients":
  test "a metered call reports kind, model and usage, returning the reply":
    let inner = LlmClient(create: proc(req: JsonNode): JsonNode =
      %*{"stop_reason": "end_turn", "usage": {"in": 7, "out": 3},
         "content": [{"type": "text", "text": "yes"}]})
    var seen: seq[JsonNode] = @[]
    var kinds: seq[string] = @[]
    let obs: Observer = proc(kind: string, ev: JsonNode) =
      kinds.add(kind)
      seen.add(ev)
    let gated = meteredClient(inner, "gate", "mini", obs)
    let res = gated.create(%*{"model": "mini"})
    assert res["content"][0]["text"].getStr() == "yes"
    assert kinds == @["llm"]
    assert seen[0]["kind"].getStr() == "gate"
    assert seen[0]["model"].getStr() == "mini"
    assert seen[0]["usage"]["in"].getInt() == 7
    assert seen[0]["usage"]["out"].getInt() == 3

  test "without an observer the client passes through silently":
    var calls = 0
    let inner = LlmClient(create: proc(req: JsonNode): JsonNode =
      inc calls
      %*{"content": []})
    let gated = meteredClient(inner, "gate", "mini")
    discard gated.create(%*{"model": "mini"})
    assert calls == 1

  test "a raising call reports nothing and raises as before":
    var kinds: seq[string] = @[]
    let inner = LlmClient(create: proc(req: JsonNode): JsonNode =
      raise newException(IOError, "down"))
    let obs: Observer = proc(kind: string, ev: JsonNode) =
      kinds.add(kind)
    let gated = meteredClient(inner, "gate", "mini", obs)
    expect IOError:
      discard gated.create(%*{"model": "mini"})
    assert kinds.len == 0

  test "an unusual shape meters zeros instead of crashing the turn":
    var kinds: seq[string] = @[]
    let inner = LlmClient(create: proc(req: JsonNode): JsonNode =
      %*{"content": [{"type": "text", "text": "x"}]})
    let obs: Observer = proc(kind: string, ev: JsonNode) =
      kinds.add(kind)
    let gated = meteredClient(inner, "consolidation", "mini", obs)
    discard gated.create(%*{"model": "mini"})
    assert kinds == @["llm"]

suite "trim hook":
  test "trim runs before the second call and nil leaves messages as they are":
    let big = "x".repeat(5000)
    var seen: seq[int] = @[]
    var secondReq: JsonNode = nil
    var calls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      inc calls
      if calls == 1:
        return toolResp("t1", "echo", %*{"text": "hi"})
      secondReq = req["messages"]
      textResp("done"))
    var messages = @[%*{"role": "user", "content": "go"}]
    let reg = echoRegistry()
    let hook: Trim = proc(msgs: var seq[JsonNode]) {.closure.} =
      seen.add(msgs.len)
      for m in msgs.mitems:
        if m.kind == JObject and m.hasKey("content") and m["content"].kind == JString and m["content"].getStr() == "go":
          m["content"] = %"go-trimmed"
      discard big
    let res = runLoop(client, "m", "sys", messages, reg, 10, 2048, nil, false, hook)
    assert res.reply == "done"
    assert seen == @[3], "trim runs once, before iteration 2"
    assert secondReq[0]["content"].getStr() == "go-trimmed"
    var plain = @[%*{"role": "user", "content": "go"}]
    let script = Script(items: @[toolResp("t1", "echo", %*{"text": "x"}), textResp("ok")])
    let res2 = runLoop(scriptedClient(script), "m", "sys", plain, echoRegistry())
    assert res2.reply == "ok"
    assert plain[0]["content"].getStr() == "go"

suite "spec 012 tool stamps":
  test "every tool event carries its call id and how long it took":
    let script = Script(items: @[toolResp("t1", "echo", %*{"text": "x"}), textResp("done")])
    var messages = @[%*{"role": "user", "content": "go"}]
    var toolEvents: seq[JsonNode] = @[]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      echoRegistry(), 10, 2048,
                      proc(kind: string, ev: JsonNode) =
                        if kind == "tool": toolEvents.add(ev))
    assert res.toolCalls[0]["call_id"].getStr() == "t1"
    assert res.toolCalls[0]["duration_ms"].getInt() >= 0
    assert toolEvents.len == 1
    assert toolEvents[0]["call_id"].getStr() == "t1"
    assert toolEvents[0]["duration_ms"].getInt() >= 0

  test "an unknown tool is stamped too, not just the happy path":
    let script = Script(items: @[toolResp("t9", "nope", %*{}), textResp("ok")])
    var messages = @[%*{"role": "user", "content": "go"}]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      echoRegistry())
    assert res.toolCalls[0]["call_id"].getStr() == "t9"
    assert res.toolCalls[0]["duration_ms"].getInt() >= 0

const localOnlyEventResult =
  "Event created: 'X' 2026-07-14T09:00 → 2026-07-14T10:00. " &
  "Saved to the local calendar only (/tmp/calendar.ics). " &
  "Not synced to Google Calendar or any other calendar app; " &
  "import the ICS manually: open /tmp/calendar.ics."

proc guardRegistry(createResult = localOnlyEventResult): ToolRegistry =
  result.register(Tool(name: "create_event", description: "e",
    inputSchema: %*{"type": "object"},
    fn: proc(args: JsonNode): string = createResult))
  result.register(Tool(name: "capability_request", description: "c",
    inputSchema: %*{"type": "object"},
    fn: proc(args: JsonNode): string =
      "Draft saved. Nothing was published."))

proc runtimeNoteCount(messages: seq[JsonNode]): int =
  for m in messages:
    if m.kind == JObject and m.hasKey("role") and
        m["role"].kind == JString and m["role"].getStr() == "user":
      let c = m["content"]
      if c.kind == JString and
          "not from the user" in c.getStr().toLowerAscii():
        inc result

suite "partial-sync capability draft guard":
  test "fires on Google sync intent plus a local-only create_event result":
    let script = Script(items: @[
      toolResp("t1", "create_event", %*{"title": "Demo"}),
      textResp("Saved locally; drafted.")])
    var messages = @[%*{"role": "user",
      "content": "Create an event for Friday and sync it to Google Calendar"}]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      guardRegistry(), 10, 2048,
                      partialSyncGuard = true)
    assert res.reply == "Saved locally; drafted."
    assert res.iterations == 2
    assert script.reqs.len == 2
    assert runtimeNoteCount(messages) == 1
    let note = messages[3]["content"].getStr()
    assert "not from the user" in note.toLowerAscii()
    assert "capability_request" in note
    assert "draft" in note
    assert script.reqs[1]["messages"][3]["content"].getStr() == note

  test "names sync_to_google_calendar or Spanish sincron as sync intent":
    for prompt in ["run sync_to_google_calendar for this event",
                   "crea el evento y sincronizalo con Google Calendar"]:
      let script = Script(items: @[
        toolResp("t1", "create_event", %*{"title": "Demo"}),
        textResp("Done")])
      var messages = @[%*{"role": "user", "content": prompt}]
      discard runLoop(scriptedClient(script), "m", "sys", messages,
                      guardRegistry(), 10, 2048,
                      partialSyncGuard = true)
      assert runtimeNoteCount(messages) == 1, prompt

  test "does not fire for a plain local event request":
    let script = Script(items: @[
      toolResp("t1", "create_event", %*{"title": "Dentist"}),
      textResp("Saved locally.")])
    var messages = @[%*{"role": "user",
      "content": "Schedule a dentist appointment on Friday at 9am"}]
    discard runLoop(scriptedClient(script), "m", "sys", messages,
                    guardRegistry(), 10, 2048,
                    partialSyncGuard = true)
    assert runtimeNoteCount(messages) == 0

  test "is off by default and does not fire without opt-in":
    let script = Script(items: @[
      toolResp("t1", "create_event", %*{"title": "Demo"}),
      textResp("Saved locally.")])
    var messages = @[%*{"role": "user",
      "content": "Create an event and sync it to Google Calendar"}]
    discard runLoop(scriptedClient(script), "m", "sys", messages,
                    guardRegistry(), 10, 2048)
    assert runtimeNoteCount(messages) == 0

  test "does not fire when capability_request was already called this turn":
    let script = Script(items: @[
      toolResp("t0", "capability_request", %*{"action": "draft"}),
      toolResp("t1", "create_event", %*{"title": "Demo"}),
      textResp("Done")])
    var messages = @[%*{"role": "user",
      "content": "Create an event and sync it to Google Calendar"}]
    let res = runLoop(scriptedClient(script), "m", "sys", messages,
                      guardRegistry(), 10, 2048,
                      partialSyncGuard = true)
    assert res.toolCalls.len == 2
    assert runtimeNoteCount(messages) == 0

  test "fires at most once even if create_event repeats":
    let script = Script(items: @[
      toolResp("t1", "create_event", %*{"title": "Demo"}),
      toolResp("t2", "create_event", %*{"title": "Demo again"}),
      textResp("Done")])
    var messages = @[%*{"role": "user",
      "content": "Create an event and sync it to Google Calendar"}]
    discard runLoop(scriptedClient(script), "m", "sys", messages,
                    guardRegistry(), 10, 2048,
                    partialSyncGuard = true)
    assert runtimeNoteCount(messages) == 1
    assert script.reqs.len == 3

  test "does not fire when the create_event result lacks the marker":
    let script = Script(items: @[
      toolResp("t1", "create_event", %*{"title": "Demo"}),
      textResp("Already exists.")])
    var messages = @[%*{"role": "user",
      "content": "Create an event and sync it to Google Calendar"}]
    discard runLoop(scriptedClient(script), "m", "sys", messages,
                    guardRegistry("Event 'Demo' already exists (not duplicated)."),
                    10, 2048, partialSyncGuard = true)
    assert runtimeNoteCount(messages) == 0

  test "does not fire for a sync-enabled success result that lacks the marker":
    let home = getTempDir() / "waku-loop-sync-ok"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    let db = connectDb(home)
    writeFile(home / "google-token.json", $ %*{"token": "access-1",
      "refresh_token": "refresh-1",
      "token_uri": "https://oauth2.googleapis.com/token",
      "client_id": "cid", "client_secret": "secret",
      "expiry": 1793183892'i64 + 3600})
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      (200, """{"id": "ev-1"}""")
    let created = db.createEvent(home, "Demo", "2026-07-14T09:00", "",
      "", "", enabled = true, calendarId = "primary", fetch = fetch,
      clock = proc(): int64 = 1793183892'i64)
    assert "Also added to Google Calendar" in created
    assert "Saved to the local calendar only" notin created
    let script = Script(items: @[
      toolResp("t1", "create_event", %*{"title": "Demo"}),
      textResp("Synced.")])
    var messages = @[%*{"role": "user",
      "content": "Create an event and sync it to Google Calendar"}]
    discard runLoop(scriptedClient(script), "m", "sys", messages,
                    guardRegistry(created), 10, 2048, partialSyncGuard = true)
    assert runtimeNoteCount(messages) == 0
    db.close()
    removeDir(home)

  test "does not fire for a sync-enabled FAILED result that lacks the marker":
    let home = getTempDir() / "waku-loop-sync-fail"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    let db = connectDb(home)
    writeFile(home / "google-token.json", $ %*{"token": "access-1",
      "refresh_token": "refresh-1",
      "token_uri": "https://oauth2.googleapis.com/token",
      "client_id": "cid", "client_secret": "secret",
      "expiry": 1793183892'i64 + 3600})
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      (403, """{"error": {"message": "Insufficient Permission"}}""")
    let created = db.createEvent(home, "Demo", "2026-07-14T09:00", "",
      "", "", enabled = true, calendarId = "primary", fetch = fetch,
      clock = proc(): int64 = 1793183892'i64)
    assert "Google Calendar sync FAILED" in created
    assert "Saved to the local calendar only" notin created
    let script = Script(items: @[
      toolResp("t1", "create_event", %*{"title": "Demo"}),
      textResp("Failed.")])
    var messages = @[%*{"role": "user",
      "content": "Create an event and sync it to Google Calendar"}]
    discard runLoop(scriptedClient(script), "m", "sys", messages,
                    guardRegistry(created), 10, 2048, partialSyncGuard = true)
    assert runtimeNoteCount(messages) == 0
    db.close()
    removeDir(home)
