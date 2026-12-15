## Observe — port of the v2 core of `waku/ops/observability.py`.
##
## Offline only: pure functions over stub events, no model, no files
## (except the mcp.json probe, which points at temp dirs).

import std/json
import std/os
import std/strutils
import std/unittest

import ../src/observe

suite "tool source":
  test "prefixes sort every tool":
    assert toolSource("treg_search", @[]) == "treg"
    assert toolSource("waku_memory_memory_search", @[]) == "waku_memory"
    assert toolSource("echo", @[]) == "local"
    assert toolSource("", @[]) == "local"
    assert toolSource("engram_mem_search", @["engram"]) == "mcp:engram"
    assert toolSource("engram_mem_search", @[]) == "local"
    assert toolSource("treg_search", @["treg"]) == "treg",
      "treg and waku_memory are never mcp servers"

suite "span kind":
  test "memory reads and writes sort out, the rest is tool":
    assert spanKind("waku_memory_memory_search") == "retrieval"
    assert spanKind("waku_memory_memory_recall") == "retrieval"
    assert spanKind("waku_memory_memory_get") == "retrieval"
    assert spanKind("waku_memory_memory_remember") == "memory_write"
    assert spanKind("waku_memory_memory_forget") == "memory_write"
    assert spanKind("waku_memory_memory_import") == "memory_write"
    assert spanKind("engram_mem_search") == "retrieval"
    assert spanKind("engram_mem_get_observation") == "retrieval"
    assert spanKind("engram_mem_recall") == "retrieval"
    assert spanKind("engram_mem_save") == "memory_write"
    assert spanKind("echo") == "tool"
    assert spanKind("treg_search") == "tool"

suite "tool type":
  test "datastore, extension, function":
    assert toolType("waku_memory") == "datastore"
    assert toolType("mcp:engram") == "datastore"
    assert toolType("local") == "function"
    assert toolType("treg") == "extension"

suite "redact":
  test "secret keys and key-shaped strings become stars":
    let clean = redact(%*{"query": "rival prices",
      "api_key": "sk-abcdef1234567890"})
    assert clean["query"].getStr() == "rival prices"
    assert clean["api_key"].getStr() == "***"
    let nested = redact(%*{"a": {"token": "x", "ok": 1},
      "b": ["Bearer abcdef1234567890"]})
    assert nested["a"]["token"].getStr() == "***"
    assert nested["a"]["ok"].getInt() == 1
    assert nested["b"][0].getStr() == "***"

suite "trace args":
  test "short args stay an object, long ones one trimmed string":
    let short = traceArgs(%*{"query": "x"})
    assert short.kind == JObject
    assert short["query"].getStr() == "x"
    let big = traceArgs(%*{"query": "y".repeat(600)})
    assert big.kind == JString
    assert big.getStr().len <= argsChars + 2,
      "499 bytes ASCII + the 3-byte ellipsis, like digest's cap"
    assert big.getStr().endsWith("…")

suite "outcome":
  test "failed lines fail, quoted failures do not":
    let (ok1, _) = outcome("failed boom")
    assert not ok1
    let (ok2, err2) = outcome("Error: down")
    assert not ok2 and err2.len > 0
    let (ok3, _) = outcome("timed out after 3s")
    assert not ok3
    let (ok4, _) = outcome("ok done")
    assert ok4
    let (ok5, _) = outcome("a clean first line\nquoting \"failed\" mid-article is fine")
    assert ok5, "only the first line is read"
    let (ok6, err6) = outcome("""{"status": 500, "error": "bad"}""")
    assert not ok6 and "bad" in err6
    let (ok7, _) = outcome("""{"status": 200}""")
    assert ok7

suite "describe":
  test "a plain local call":
    let d = describe(%*{"tool": "echo", "args": %*{"text": "hi"},
      "output": "echo:hi"})
    assert d["source"].getStr() == "local"
    assert d["span"].getStr() == "tool"
    assert d["ok"].getBool()
    assert not d.hasKey("error")

  test "a failure carries its first line":
    let d = describe(%*{"tool": "echo", "args": %*{},
      "output": "failed boom\nsecond line here"})
    assert not d["ok"].getBool()
    assert d["error"].getStr() == "failed boom\nsecond line here"

  test "a treg answer names its cost and provider":
    let d = describe(%*{"tool": "treg_search", "args": newJObject(),
      "output": $(%*{"cost_usd": 0.007, "provider": "tomba",
        "endpoint_id": "tomba.email.find"})})
    assert d["source"].getStr() == "treg"
    assert d["cost_usd"].getFloat() == 0.007
    assert d["provider"].getStr() == "tomba"
    assert d["endpoint_id"].getStr() == "tomba.email.find"

  test "a memory search keeps query, counts and ids":
    let d = describe(%*{"tool": "waku_memory_memory_search",
      "args": %*{"query": "rivals"},
      "output": $(%*{"entries": [{"id": "a"}, {"id": "b"}, {"x": 1}],
        "retrieval_trace_id": "rt_1"})})
    assert d["span"].getStr() == "retrieval"
    assert d["query"].getStr() == "rivals"
    assert d["results"].getInt() == 3
    assert d["memory_ids"] == %*["a", "b"]
    assert d["retrieval_trace_id"].getStr() == "rt_1"

  test "a v2 line's own fields win over derivation":
    let d = describe(%*{"tool": "echo", "args": %*{}, "output": "hi",
      "v": 2, "source": "treg", "ok": false})
    assert d["source"].getStr() == "treg"
    assert not d["ok"].getBool()

suite "genai attributes":
  test "an llm event maps providers, model, usage and chat":
    let a = genaiAttributes("llm", %*{"provider": "anthropic",
      "model": "m", "usage": {"in": 10, "out": 5},
      "stop_reason": "end_turn"})
    assert a["gen_ai.provider.name"].getStr() == "anthropic"
    assert a["gen_ai.request.model"].getStr() == "m"
    assert a["gen_ai.usage.input_tokens"].getInt() == 10
    assert a["gen_ai.usage.output_tokens"].getInt() == 5
    assert a["gen_ai.response.finish_reasons"] == %*["end_turn"]
    assert a["gen_ai.operation.name"].getStr() == "chat"

  test "a memory read maps names, counts and the store":
    let a = genaiAttributes("tool", %*{"tool": "waku_memory_memory_search",
      "source": "waku_memory", "span": "retrieval", "query": "q",
      "results": 2, "call_id": "c1", "cost_usd": 0.01})
    assert a["gen_ai.tool.name"].getStr() == "waku_memory_memory_search"
    assert a["gen_ai.memory.query.text"].getStr() == "q"
    assert a["gen_ai.memory.record.count"].getInt() == 2
    assert a["gen_ai.operation.name"].getStr() == "search_memory"
    assert a["gen_ai.tool.type"].getStr() == "datastore"
    assert a["gen_ai.memory.store.id"].getStr() == "waku_memory"
    assert a["waku.cost.usd"].getFloat() == 0.01

suite "traceRecord own fields win":
  test "a sanitized worker tool event keeps its own ok":
    # worker-live-tools T2: gather scans emit {tool, duration_ms, ok}
    # with no output; describe() derives ok from the empty output and
    # used to overwrite an honest ok=false with true. The event's own
    # fields win over derived ones (describe's stated contract).
    let rec = traceRecord(%*{"tool": "github_read", "duration_ms": 12,
      "ok": false}, "t_1")
    assert rec["tool"].getStr() == "github_read"
    assert rec["duration_ms"].getInt() == 12
    assert rec["ok"].getBool() == false
    assert rec["source"].getStr() == "local"

  test "a loop tool event without ok still derives it from output":
    let rec = traceRecord(%*{"tool": "echo", "output": "Error: boom",
      "args": %*{"x": 1}}, "t_1")
    assert rec["ok"].getBool() == false
    assert rec["tool"].getStr() == "echo"

  test "args stringified by the cap are flagged truncated, short ones are not":
    let big = traceRecord(%*{"tool": "echo", "output": "ok",
      "args": %*{"query": "y".repeat(600)}}, "t_1")
    assert big["args"].kind == JString
    assert big["args_truncated"].getBool() == true
    let short = traceRecord(%*{"tool": "echo", "output": "ok",
      "args": %*{"x": 1}}, "t_1")
    assert short["args"].kind == JObject
    assert not short.hasKey("args_truncated")
    # A stale incoming flag on an intact event does not survive:
    # the event's own fields copy through, this one must not lie.
    let stale = traceRecord(%*{"tool": "echo", "output": "ok",
      "args": %*{"x": 1}, "args_truncated": true}, "t_1")
    assert stale["args"].kind == JObject
    assert not stale.hasKey("args_truncated")

suite "mcp server names":
  test "missing or broken mcp.json reads as no servers":
    assert mcpServerNames("/nonexistent-dir-xyz") == @[]
    let home = getTempDir() / "observe_probe"
    createDir(home)
    writeFile(home / "mcp.json", "not json")
    assert mcpServerNames(home) == @[]
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "a"}, {"name": "engram"}, {"x": 1}]}""")
    assert mcpServerNames(home) == @["engram", "a"]
