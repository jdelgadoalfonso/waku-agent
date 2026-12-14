## Wire-format bridge — port of `OpenAICompatClient`'s pure half in
## `waku/loop/models.py` (`_to_openai`, `_create` response shaping, the
## max_tokens key fallback rule).
##
## The loop speaks one dialect (Anthropic Messages shape, JSON here); this
## module translates requests and responses for OpenAI-style
## chat.completions endpoints. Streaming reassembly (3b) and the HTTP
## transport (3e) build on these shapes.
##
## Shapes (all `JsonNode`):
## - anthropic message: `{"role":.., "content": str | [blocks]}`,
##   text block `{"type":"text","text":..}`,
##   tool block `{"type":"tool_use","id":..,"name":..,"input":{..},"extra"?}`.
##   `extra` carries Gemini's `thought_signature` (absent otherwise).
## - assembled response: `{"stop_reason":..,
##   "usage":{"in":..,"out":..}, "content":[blocks]}`.

import std/json
import std/strutils

proc jget*(node: JsonNode, key: string): JsonNode =
  ## Nil-safe field read: nil node, missing key and non-object all yield
  ## `JNull`, never nil. (`std/json.getOrDefault` returns nil for a missing
  ## key — a segfault waiting to happen on `.kind` — and a nil node itself
  ## dereferences before any kind check can run.)
  if not node.isNil and node.kind == JObject and node.hasKey(key):
    return node[key]
  return newJNull()

proc extraTruthy*(node: JsonNode): bool =
  ## Python-truthy for the `extra` (thought_signature) carrier: `if extra:`
  ## drops None AND empty containers/strings, not just null.
  if node.isNil:
    return false
  case node.kind
  of JNull: false
  of JObject, JArray: node.len > 0
  of JString: node.getStr().len > 0
  of JBool: node.getBool()
  of JInt: node.getInt() != 0
  of JFloat: node.getFloat() != 0.0

proc findTagOpen(s: string, tag: string): int =
  ## Index of `<tag` where the name ends at a tag boundary (`>`,
  ## whitespace, `/`), so `tool_call` never matches `<tool_calls>`.
  let needle = "<" & tag
  var i = s.find(needle)
  while i >= 0:
    let after = i + needle.len
    if after >= s.len or s[after] in {'>', ' ', '\t', '\n', '/'}:
      return i
    i = s.find(needle, i + 1)
  -1

proc stripLeakedToolMarkup*(s: string): string =
  ## Remove tool-call markup a model leaked into its TEXT instead of
  ## emitting structured calls (live 2026-12-10: the no-tools brief
  ## worker answered with a raw `</tool_calls><tool_call>...` block
  ## over the briefing and the chat rendered it verbatim). Paired
  ## blocks for the known envelopes go first, outermost first, so
  ## nested invoke/parameter children vanish with their parent; then
  ## orphan openers and closers. Only the envelope tags are touched:
  ## ordinary XML in an answer survives.
  ##
  ## Second dialect (live 2026-12-11, same worker): angle-tag pairs
  ## without slashes — `<tool_calls_section_begin>` …
  ## `<tool_call_argument_end>` — whose names end in `_begin`, so the
  ## exact-name pass below cannot see them. Those pairs go first,
  ## outermost (section, call, argument) to innermost, before the
  ## slash-tagged envelopes.
  result = s
  for base in ["tool_calls_section", "tool_call", "tool_call_argument"]:
    while true:
      let openIdx = findTagOpen(result, base & "_begin")
      if openIdx < 0:
        break
      let closeTag = "<" & base & "_end>"
      let closeIdx = result.find(closeTag, openIdx)
      if closeIdx >= 0:
        result = result[0 ..< openIdx] &
          result[closeIdx + closeTag.len .. ^1]
      else:
        let gt = result.find(">", openIdx)
        if gt < 0:
          break
        let suffix = if gt + 1 < result.len: result[gt + 1 .. ^1] else: ""
        result = result[0 ..< openIdx] & suffix
    result = result.replace("<" & base & "_end>", "")
  for tag in ["atem:function_calls", "tool_calls", "tool_call", "invoke",
      "parameter"]:
    while true:
      let openIdx = findTagOpen(result, tag)
      if openIdx < 0:
        break
      let closeTag = "</" & tag & ">"
      let closeIdx = result.find(closeTag, openIdx)
      if closeIdx >= 0:
        result = result[0 ..< openIdx] &
          result[closeIdx + closeTag.len .. ^1]
      else:
        let gt = result.find(">", openIdx)
        if gt < 0:
          break
        let suffix = if gt + 1 < result.len: result[gt + 1 .. ^1] else: ""
        result = result[0 ..< openIdx] & suffix
    result = result.replace("</" & tag & ">", "")
  # Markup removal leaves the lines it occupied behind: collapse
  # 3+ newlines to a paragraph break and trim edge newlines.
  while "\n\n\n" in result:
    result = result.replace("\n\n\n", "\n\n")
  result = result.strip(leading = true, trailing = true, chars = {'\n'})

proc textOf*(blocks: JsonNode): string =
  ## Concatenated text of an assistant content-block list, with leaked
  ## tool-call markup stripped (see `stripLeakedToolMarkup`). A nil or
  ## non-array node is no blocks: provider JSON may omit `content`.
  if blocks.isNil or blocks.kind != JArray:
    return ""
  for b in blocks:
    if b.kind == JObject and b.jget("type").getStr() == "text":
      result.add(b.jget("text").getStr())
  result = stripLeakedToolMarkup(result)

proc toolResultText(node: JsonNode): string =
  ## A tool_result's text: the string itself, or an array of text blocks
  ## flattened (the array form is legal Anthropic; reading it with
  ## `getStr` dropped it to ""). Anything else is no text.
  if node.isNil:
    return ""
  case node.kind
  of JString:
    result = node.getStr()
  of JArray:
    for item in node:
      if item.kind == JString:
        result.add(item.getStr())
      elif item.kind == JObject:
        result.add(item.jget("text").getStr())
  else:
    discard

proc toOpenAi*(model: string, messages: JsonNode, maxTokens: int,
               system = "", tools = newJArray()): JsonNode =
  ## Anthropic-shape turn -> OpenAI chat.completions kwargs.
  ## Port of `_to_openai` (request key: `max_completion_tokens`).
  var oaiMessages = newJArray()
  if system.len > 0:
    oaiMessages.add(%*{"role": "system", "content": system})
  let msgs = if messages.isNil or messages.kind != JArray: newJArray()
             else: messages
  for m in msgs:
    let role = m.jget("role").getStr()
    let content = m.jget("content")
    if content.kind == JString:
      oaiMessages.add(%*{"role": role, "content": content.getStr()})
    elif role == "assistant":
      var calls = newJArray()
      let blocks = if content.kind == JArray: content else: newJArray()
      for b in blocks:
        if b.jget("type").getStr() != "tool_use":
          continue
        var call = %*{"id": b.jget("id").getStr(), "type": "function",
          "function": {"name": b.jget("name").getStr(),
                       "arguments": $b.jget("input")}}
        let extra = b.jget("extra")
        if extraTruthy(extra):
          call["extra_content"] = extra
        calls.add(call)
      var entry = %*{"role": "assistant", "content": nil}
      let text = textOf(content)
      if text.len > 0:
        entry["content"] = %text
      if calls.len > 0:
        entry["tool_calls"] = calls
      oaiMessages.add(entry)
    else:
      # anthropic tool_result blocks -> one 'tool' message each. Anything
      # else in the list converts to nothing on both sides (Python's
      # `block.get` guard skips it just as silently).
      let blocks = if content.kind == JArray: content else: newJArray()
      for b in blocks:
        if b.kind == JObject and b.jget("type").getStr() == "tool_result":
          oaiMessages.add(%*{"role": "tool",
            "tool_call_id": b.jget("tool_use_id").getStr(),
            "content": toolResultText(b.jget("content"))})
  result = %*{"model": model, "messages": oaiMessages,
              "max_completion_tokens": maxTokens}
  if not tools.isNil and tools.kind == JArray and tools.len > 0:
    var converted = newJArray()
    for t in tools:
      converted.add(%*{"type": "function",
        "function": {"name": t.jget("name").getStr(),
                     "description": t.jget("description").getStr(),
                     "parameters": t.jget("input_schema")}})
    result["tools"] = converted

proc shouldRetryWithMaxTokens*(errMsg: string): bool =
  ## Retry with the legacy `max_tokens` key ONLY when the error is about
  ## that parameter. Port of the `_call` guard (retrying any error buried
  ## real failures, e.g. a gpt-5.x call failing for another reason).
  let m = errMsg.toLowerAscii()
  "max_completion_tokens" in m or "max_tokens" in m

proc withMaxTokensKey*(kwargs: JsonNode): JsonNode =
  ## Swap `max_completion_tokens` for the legacy `max_tokens` key.
  if kwargs.isNil:
    return nil
  result = copy(kwargs)
  if result.kind != JObject:
    return result
  if result.hasKey("max_completion_tokens"):
    result["max_tokens"] = result["max_completion_tokens"]
    result.delete("max_completion_tokens")

proc fromOpenAi*(model: string, response: JsonNode): JsonNode =
  ## OpenAI chat.completions response -> assembled Anthropic-shape message.
  ## Port of `_create`: empty choices surface the endpoint's error text,
  ## `extra_content` (thought_signature) rides along for the echo-back.
  let choices = response.jget("choices")
  if choices.kind != JArray or choices.len == 0:
    let err = response.jget("error")
    # Deviation in quoting only: Python interpolates the raw error object
    # (`str(dict)`), Nim renders it as JSON (`$`). Same object, same info.
    let detail = if err.kind == JNull or err.kind == JObject and err.len == 0:
      "endpoint returned no choices"
    else:
      $err
    raise newException(CatchableError, model & ": " & detail)
  let message = choices[0].jget("message")
  var blocks = newJArray()
  let content = message.jget("content")
  if content.kind == JString and content.getStr().len > 0:
    blocks.add(%*{"type": "text", "text": content.getStr()})
  let calls = message.jget("tool_calls")
  if calls.kind == JArray:
    for c in calls:
      let fnNode = c.jget("function")
      let argStr = fnNode.jget("arguments").getStr("{}")
      # Missing/empty arguments mean `{}` (mirrors `or "{}"`). Present but
      # invalid JSON raises, same as Python's `json.loads` — a truncated
      # stream is a transport fault, not a callable tool call. Arguments
      # that parse to a non-object coerce to `{}` — every consumer reads
      # tool args as an object (`strArg` and kin treat anything else as
      # empty), so an array here would only crash further downstream.
      var parsed = if argStr.len == 0: newJObject() else: parseJson(argStr)
      if parsed.kind != JObject:
        parsed = newJObject()
      var toolBlock = %*{"type": "tool_use", "id": c.jget("id").getStr(),
        "name": fnNode.jget("name").getStr(), "input": parsed}
      if c.hasKey("extra_content"):
        toolBlock["extra"] = c["extra_content"]
      blocks.add(toolBlock)
  let usage = response.jget("usage")
  # Divergence from the frozen Python oracle (`waku/loop/models.py`): the
  # Nim port is the official implementation (Python will be removed), so
  # `finish_reason` maps honestly instead of collapsing to `end_turn`.
  let finishNode = choices[0].jget("finish_reason")
  let finish = if finishNode.kind == JString: finishNode.getStr() else: ""
  var stopReason = "end_turn"
  case finish
  of "tool_calls", "function_call":
    stopReason = "tool_use"
  of "length":
    stopReason = "max_tokens"
  of "stop", "":
    stopReason = "end_turn"
  else:
    stopReason = finish
  result = %*{"stop_reason": stopReason, "content": blocks,
    "usage": {"in": 0, "out": 0}}
  if calls.kind == JArray and calls.len > 0:
    result["stop_reason"] = % "tool_use"
  if usage.kind == JObject:
    if usage.hasKey("prompt_tokens"):
      result["usage"]["in"] = usage["prompt_tokens"]
    if usage.hasKey("completion_tokens"):
      result["usage"]["out"] = usage["completion_tokens"]
