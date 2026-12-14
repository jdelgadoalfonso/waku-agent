## Phase 3b tests: OpenAI SSE reassembly gate. Pure and offline: parsed
## chunk objects in, assembled message out. The chunk sequences below mirror
## real `chat.completions` streams with `stream_options.include_usage`.

import std/json
import std/unittest

import ../src/sse
import ../src/wire

proc feedAll(chunks: JsonNode): tuple[state: OpenAiSse, deltas: seq[string]] =
  var st: OpenAiSse
  var deltas: seq[string] = @[]
  for c in chunks:
    for d in feedOpenAi(st, c):
      deltas.add(d)
  (st, deltas)

suite "phase 3b openai reassembly":
  test "text across chunks plus a usage tail assembles":
    let (st, deltas) = feedAll(%*[
      {"choices": [{"delta": {"content": "Hello"}}]},
      {"choices": [{"delta": {"content": " world"}}]},
      {"choices": [], "usage": {"prompt_tokens": 7, "completion_tokens": 2}}])
    assert deltas == @["Hello", " world"]
    let msg = finalOpenAi(st)
    assert msg["content"] == %*[{"type": "text", "text": "Hello world"}]
    assert msg["usage"] == %*{"in": 7, "out": 2}
    assert msg["stop_reason"].getStr() == "end_turn"

  test "one tool call reassembles across split args":
    let (st, _) = feedAll(%*[
      {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "t1",
        "function": {"name": "ping", "arguments": ""}}]}}]},
      {"choices": [{"delta": {"tool_calls": [{"index": 0,
        "function": {"arguments": "{\"loud\":"}}]}}]},
      {"choices": [{"delta": {"tool_calls": [{"index": 0,
        "function": {"arguments": "true}"}}]}}]}])
    let msg = finalOpenAi(st)
    assert msg["stop_reason"].getStr() == "tool_use"
    assert msg["content"] == %*[{"type": "tool_use", "id": "t1",
      "name": "ping", "input": {"loud": true}}]

  test "two interleaved calls keep index order with mixed text":
    let (st, deltas) = feedAll(%*[
      {"choices": [{"delta": {"content": "on it",
        "tool_calls": [{"index": 1, "id": "tB",
          "function": {"name": "b", "arguments": "{\"x\":2}"}}]}}]},
      {"choices": [{"delta": {
        "tool_calls": [{"index": 0, "id": "tA",
          "function": {"name": "a", "arguments": "{}"}}]}}]}])
    assert deltas == @["on it"]
    let msg = finalOpenAi(st)
    assert msg["content"][0] == %*{"type": "text", "text": "on it"}
    assert msg["content"][1]["id"].getStr() == "tB"
    assert msg["content"][2]["id"].getStr() == "tA"

  test "empty args become an empty object":
    let (st, _) = feedAll(%*[
      {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "t1",
        "function": {"name": "ping"}}]}}]}])
    assert finalOpenAi(st)["content"][0]["input"] == %*{}

  test "mid-stream provider error after deltas raises, text kept":
    var st: OpenAiSse
    var deltas: seq[string] = @[]
    for d in feedOpenAi(st, %*{"choices": [{"delta": {"content": "Hel"}}]}):
      deltas.add(d)
    try:
      discard feedOpenAi(st, %*{"error": {"message":
        "provider blew up mid-stream", "type": "server_error"}})
      assert false, "must raise"
    except CatchableError as e:
      assert e.msg == "provider blew up mid-stream"
    assert deltas == @["Hel"]

  test "recorded stream error also fails final assembly":
    var st: OpenAiSse
    discard feedOpenAi(st, %*{"choices": [{"delta": {"content": "Hel"}}]})
    try:
      discard feedOpenAi(st, %*{"error": {"message": "mid-stream boom"}})
      assert false, "must raise"
    except CatchableError:
      discard
    try:
      discard finalOpenAi(st)
      assert false, "final must raise too"
    except CatchableError as e:
      assert e.msg == "mid-stream boom"

  test "provider error before any delta raises immediately":
    var st: OpenAiSse
    try:
      discard feedOpenAi(st, %*{"error": {"message": "early boom"}})
      assert false, "must raise"
    except CatchableError as e:
      assert e.msg == "early boom"

  test "string-shaped provider error raises with its text":
    var st: OpenAiSse
    try:
      discard feedOpenAi(st, %*{"error": "string boom"})
      assert false, "must raise"
    except CatchableError as e:
      assert e.msg == "string boom"

  test "a null error field is benign and ignored":
    let (st, deltas) = feedAll(%*[
      {"error": nil, "choices": [{"delta": {"content": "ok"}}]}])
    assert deltas == @["ok"]
    assert finalOpenAi(st)["content"] ==
      %*[{"type": "text", "text": "ok"}]

  test "thought_signature extra_content rides onto the tool_use block":
    var st: OpenAiSse
    var deltas: seq[string] = @[]
    for chunk in [%*{"choices": [{"delta": {"content": "on it"}}]},
      %*{"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "t1",
        "extra_content": {"google": {"thought_signature": "SIG123"}},
        "function": {"name": "ping", "arguments": ""}}]}}]},
      %*{"choices": [{"delta": {"tool_calls": [{"index": 0,
        "function": {"arguments": "{\"x\":1}"}}]}}]}]:
      for d in feedOpenAi(st, chunk):
        deltas.add(d)
    assert deltas == @["on it"]
    let msg = finalOpenAi(st)
    assert msg["content"][0] == %*{"type": "text", "text": "on it"}
    let callBlock = msg["content"][1]
    assert callBlock["extra"] ==
      %*{"google": {"thought_signature": "SIG123"}}
    assert callBlock["input"] == %*{"x": 1}
    let back = toOpenAi("m", %*[{"role": "assistant",
      "content": [callBlock]}], 10)
    assert back["messages"][0]["tool_calls"][0]["extra_content"] ==
      %*{"google": {"thought_signature": "SIG123"}}

  test "extra_content arriving in a later chunk lands on its slot":
    let (st, _) = feedAll(%*[
      {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "t1",
        "function": {"name": "ping", "arguments": "{}"}}]}}]},
      {"choices": [{"delta": {"tool_calls": [{"index": 0,
        "extra_content": {"google": {"thought_signature": "LATE"}}}]}}]}])
    assert finalOpenAi(st)["content"][0]["extra"] ==
      %*{"google": {"thought_signature": "LATE"}}

  test "reasoning_content is thinking: never text, never a block":
    let (st, deltas) = feedAll(%*[
      {"choices": [{"delta": {"reasoning_content": "secret thought",
        "content": "answer"}}]}])
    assert deltas == @["answer"]
    assert finalOpenAi(st)["content"] ==
      %*[{"type": "text", "text": "answer"}]

  test "truncated args raise instead of calling with garbage":
    let (st, _) = feedAll(%*[
      {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "t1",
        "function": {"name": "ping", "arguments": "{\"loud\":"}}]}}]}])
    try:
      discard finalOpenAi(st)
      assert false, "must raise"
    except JsonParsingError:
      discard
