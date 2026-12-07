## T1.1 pins: the parent <-> worker stdio contract is pure and offline.
## Task lines carry trace/turn/budget; child lines carry a known type,
## trace/turn/agent/pid/object payload. Malformed rows are rejected
## with a named reason, never stored half-drawn.

import std/json
import std/unittest

import ../src/delegation

suite "delegation task message":
  test "taskMessage reads the wire task field":
    assert taskMessage(makeTaskLine("t_1", "t_2", "echo hi", "", 1, 1)) == "echo hi"
    assert taskMessage(%*{"v": 1}) == ""

suite "delegation contract T1.1":

  test "task line round-trips with budget":
    let line = makeTaskLine("t_abc", "t_def", "gather news", "ctx",
        30000, 8)
    var err = ""
    assert parseTaskLine(line, err)
    assert err == ""
    assert line["budget"]["timeout_ms"].getInt() == 30000
    assert line["budget"]["max_tool_calls"].getInt() == 8

  test "task line rejects missing trace, turn, budget":
    var err = ""
    assert not parseTaskLine(%*{"v": 1}, err)
    assert err.len > 0
    assert not parseTaskLine(
        %*{"v": 1, "trace_id": "t_1", "turn_id": "t_2", "task": "x"}, err)

  test "child line round-trips, non-object payload becomes {}":
    let line = makeChildLine("event", "t_abc", "t_def", "gather", 0,
        %*{"route": "full"})
    var err = ""
    assert parseChildLine(line, err)
    assert err == ""
    let coerced = makeChildLine("text", "t_abc", "t_def", "gather", 0,
        newJString("nope"))
    assert coerced["payload"].kind == JObject

  test "child line rejects unknown type and missing agent":
    var err = ""
    assert not parseChildLine(%*{"v": 1, "type": "wave", "trace_id": "t_1",
        "turn_id": "t_2", "agent": "gather", "pid": 0, "payload": {}}, err)
    assert err == "unknown type"
    assert not parseChildLine(%*{"v": 1, "type": "done", "trace_id": "t_1",
        "turn_id": "t_2", "agent": "", "pid": 0, "payload": {}}, err)

  test "only the five child types pass":
    for kind in ["text", "event", "cost", "done", "error"]:
      assert isKnownChildType(kind)
    assert not isKnownChildType("route")
    assert not isKnownChildType("")

suite "delegation contract v2 graph-builder":
  test "v2 task line round-trips with goal targets curated capabilities no_compile":
    let goal = %*{"kind": "skill", "slug": "mi-skill",
      "when_to_use": "cuando se usa", "tasks": ["tag1"],
      "contract": "devuelve grafo"}
    let targets = %*[{"name": "llm-summary", "kind": "llm"}]
    let curated = %*{"mem_text": "hechos", "skill_md": "# SKILL",
      "cards": []}
    let caps = %*{"can_read": ["validator_dryrun"], "can_write": []}
    let line = makeTaskLineV2("t_abc", "t_def", "build mi-skill", "ctx",
      30000, 8, goal, targets, curated, caps, "", true)
    var err = ""
    assert parseTaskLine(line, err), err
    assert line["v"].getInt() == 2
    assert taskGoal(line) == goal
    assert taskTargets(line) == targets
    assert taskContextCurated(line) == curated
    assert taskCapabilities(line) == caps
    assert taskNoCompile(line) == true

  test "v1 lines still parse after v2 lands":
    var err = ""
    assert parseTaskLine(makeTaskLine("t_1", "t_2", "echo hi", "", 1, 1), err)
    assert parseChildLine(makeChildLine("done", "t_1", "t_2", "gather", 0,
      %*{"reply": "hi"}), err)

  test "v2 done payload carries graph_json and validation_report":
    let payload = makeGraphBuilderPayload("listo", %*{"name": "g"},
      %*{"ok": true, "errors": []}, %*[], %*[], %*[], %*{"kind": "plugin"}, %*[])
    assert payload["graph_json"]["name"].getStr() == "g"
    assert payload["validation_report"]["ok"].getBool() == true
    assert payload["facts_to_keep"].kind == JArray
    let line = makeChildLine("done", "t_1", "t_2", "graph-builder:mi-skill", 0, payload)
    var err = ""
    assert parseChildLine(line, err), err
