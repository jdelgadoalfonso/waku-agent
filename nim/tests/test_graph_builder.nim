## T2 RED: graph-builder as a headless worker turn.
##
## Pure turn logic for `waku --role worker --agent graph-builder:<slug>`,
## mirroring `worker_gather.nim` and `worker_plugin.nim`. The injected
## validator and generator keep this suite offline: no model call, no
## `state.db`, no compile. The worker authoring the graph runs through
## `runGraphBuilderWorker`; here the closures are recordings.

import std/json
import std/strutils
import std/unittest

import ../src/delegation
import ../src/worker_graph_builder

let goodGraph = %*{
  "name": "mi-skill",
  "abi": 1,
  "tasks": ["tag1"],
  "nodes": [
    {"name": "summary", "kind": "llm", "inKeys": ["message"],
     "outKey": "reply", "needs": ["llm"],
     "prompt": "Resume {{message}}"}
  ]
}

proc v2Task(): JsonNode =
  ## The parcel T1 puts on the wire: explicit goal, targets and the
  ## parent-curated context. Nothing here is discovered by the child.
  makeTaskLineV2("t_1", "t_2", "build mi-skill", "", 30000, 8,
    %*{"kind": "skill", "slug": "mi-skill",
       "when_to_use": "resumir", "tasks": ["tag1"],
       "contract": "devuelve reply"},
    %*[{"name": "summary", "kind": "llm"}],
    %*{"mem_text": "hechos", "skill_md": "# Skill", "cards": []},
    %*{"can_read": ["validator_dryrun", "skillgen_dryrun"],
       "can_write": []},
    "", true)

let okValidate: ValidateFn = proc(graph: JsonNode): JsonNode {.closure.} =
  %*{"ok": true, "errors": []}

suite "worker graph-builder T2":

  test "valid v2 task answers event, then done with graph_json and report":
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      %*{"reply": "draft ready", "graph_json": goodGraph}
    let lines = runGraphBuilderWorker(v2Task(), okValidate, generate)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "event"
    assert lines[0]["payload"]["kind"].getStr() == "node_end"
    assert lines[0]["agent"].getStr() == "graph-builder:mi-skill"
    assert lines[1]["type"].getStr() == "done"
    let payload = lines[1]["payload"]
    assert payload["reply"].getStr() == "draft ready"
    assert payload["graph_json"]["name"].getStr() == "mi-skill"
    assert payload["validation_report"]["ok"].getBool() == true
    assert payload["facts_to_keep"].kind == JArray
    assert payload["tool_intents"].kind == JArray
    assert payload["trace_events"].kind == JArray
    assert payload["logs"].kind == JArray

  test "the validator sees the generated graph, not the task":
    var seen = newJNull()
    let validate: ValidateFn = proc(graph: JsonNode): JsonNode {.closure.} =
      seen = graph
      %*{"ok": true, "errors": []}
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      %*{"reply": "draft ready", "graph_json": goodGraph}
    discard runGraphBuilderWorker(v2Task(), validate, generate)
    assert seen["name"].getStr() == "mi-skill"

  test "usage rides one cost line before done, with the task's model":
    var task = v2Task()
    task["budget"]["model"] = %"child-model"
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      %*{"reply": "draft ready", "graph_json": goodGraph,
         "usage": {"kind": "skill_graph", "model": "parent-model",
                   "in": 5, "out": 7}}
    let lines = runGraphBuilderWorker(task, okValidate, generate)
    assert lines.len == 3
    assert lines[1]["type"].getStr() == "cost"
    assert lines[1]["trace_id"].getStr() == "t_1"
    assert lines[1]["turn_id"].getStr() == "t_2"
    assert lines[1]["payload"]["in"].getInt() == 5
    assert lines[1]["payload"]["out"].getInt() == 7
    assert lines[1]["payload"]["model"].getStr() == "child-model"
    assert lines[2]["type"].getStr() == "done"

  test "no usage means no cost line":
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      %*{"reply": "draft ready", "graph_json": goodGraph}
    let lines = runGraphBuilderWorker(v2Task(), okValidate, generate)
    for line in lines:
      assert line["type"].getStr() != "cost"

  test "invalid task answers a single error and runs nothing":
    var ran = false
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      ran = true
      %*{"reply": "unreachable", "graph_json": goodGraph}
    let lines = runGraphBuilderWorker(%*{"v": 1}, okValidate, generate)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert lines[0]["payload"]["message"].getStr().contains("invalid task")
    assert not ran

  test "a failing generator answers a single error, never raises":
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      raise newException(CatchableError, "draft boom")
    let lines = runGraphBuilderWorker(v2Task(), okValidate, generate)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert lines[0]["payload"]["message"].getStr().contains("draft boom")

  test "a failing validator answers a single error, never raises":
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      %*{"reply": "draft ready", "graph_json": goodGraph}
    let validate: ValidateFn = proc(graph: JsonNode): JsonNode {.closure.} =
      raise newException(CatchableError, "validator boom")
    let lines = runGraphBuilderWorker(v2Task(), validate, generate)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert lines[0]["payload"]["message"].getStr().contains("validator boom")

  test "an empty reply answers a single error instead of success":
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      %*{"reply": "  ", "graph_json": goodGraph}
    let lines = runGraphBuilderWorker(v2Task(), okValidate, generate)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert lines[0]["payload"]["message"].getStr().contains("answered nothing")

  test "an empty reply that still spent tokens books cost, then error":
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      %*{"reply": "", "graph_json": goodGraph,
         "usage": {"kind": "skill_graph", "model": "m",
                   "in": 4, "out": 1}}
    let lines = runGraphBuilderWorker(v2Task(), okValidate, generate)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "cost"
    assert lines[0]["payload"]["in"].getInt() == 4
    assert lines[1]["type"].getStr() == "error"
    assert lines[1]["payload"]["message"].getStr().contains("answered nothing")

suite "worker graph-builder v1 compatibility":

  test "a v1 line without v2 keys reads defaults and still runs":
    assert taskGraphBuilderModel(%*{"v": 1}) == ""
    assert taskGraphBuilderContextCurated(%*{"v": 1}).kind == JObject
    assert taskGraphBuilderContextCurated(%*{"v": 1}).len == 0
    let generate: GenerateFn = proc(task: JsonNode): JsonNode {.closure.} =
      %*{"reply": "draft ready", "graph_json": goodGraph}
    let lines = runGraphBuilderWorker(
      makeTaskLine("t_1", "t_2", "build a skill", "", 30000, 8),
      okValidate, generate)
    assert lines.len == 2
    assert lines[1]["type"].getStr() == "done"
    assert lines[1]["agent"].getStr() == "graph-builder"
    assert lines[1]["payload"]["graph_json"]["name"].getStr() == "mi-skill"
    assert lines[1]["payload"]["validation_report"]["ok"].getBool()

suite "worker graph-builder readers":

  test "taskGraphBuilderModel reads top-level or budget model, else inherit":
    assert taskGraphBuilderModel(%*{"model": "worker-model"}) ==
      "worker-model"
    assert taskGraphBuilderModel(
      %*{"budget": {"model": "budget-model"}}) == "budget-model"
    assert taskGraphBuilderModel(
      %*{"model": "worker-model", "budget": {"model": "budget-model"}}) ==
      "worker-model"
    assert taskGraphBuilderModel(%*{"v": 2}) == ""
    assert taskGraphBuilderModel(%*{"model": 7}) == ""
    assert taskGraphBuilderModel(%*{"model": "  "}) == ""

  test "taskGraphBuilderModel reads the raw line, inherit otherwise":
    assert taskGraphBuilderModel("""{"budget":{"model":"m"}}""") == "m"
    assert taskGraphBuilderModel("not json") == ""
    assert taskGraphBuilderModel("""{"model":7}""") == ""

  test "taskGraphBuilderContextCurated reads the object, empty otherwise":
    let curated = %*{"mem_text": "hechos", "skill_md": "# Skill",
      "cards": []}
    assert taskGraphBuilderContextCurated(%*{"context_curated": curated}) ==
      curated
    assert taskGraphBuilderContextCurated(%*{"v": 2}).len == 0
    assert taskGraphBuilderContextCurated(%*{"context_curated": 7}).len == 0

  test "taskGraphBuilderContextCurated reads the raw line, empty otherwise":
    assert taskGraphBuilderContextCurated(
      """{"context_curated":{"mem_text":"x"}}""")["mem_text"].getStr() == "x"
    assert taskGraphBuilderContextCurated("not json").kind == JObject
    assert taskGraphBuilderContextCurated("not json").len == 0
    assert taskGraphBuilderContextCurated("""{"context_curated":7}""").len == 0
