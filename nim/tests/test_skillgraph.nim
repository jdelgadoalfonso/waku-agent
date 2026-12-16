## Skill graph validator (T1): the security boundary before compilation.
##
## Validates the restricted plugin manifest subset that skills may use:
## kinds llm+router only, needs ⊆ {llm}, prompt strings, DAG reachable
## from the first node. Every rejection shape is pinned here.

import std/algorithm
import std/json
import std/os
import std/strutils
import std/tables
import std/unittest

import ../src/config
import ../src/graph/skillgraph
import ../src/tools
import ../src/workertools

proc validGraph(): JsonNode =
  ## Minimal valid skill graph: one llm node. Its outKey is `reply`: a
  ## lone llm node's other outKeys are read by nobody (S3, below).
  %*{
    "name": "summarize",
    "abi": 1,
    "nodes": [
      {"name": "summarize", "kind": "llm", "inKeys": ["message"],
       "outKey": "reply", "needs": ["llm"],
       "prompt": "Summarize: {{message}}"}
    ]
  }

suite "skill graph validator":

  test "accepts a minimal valid llm node":
    let g = validateSkillGraph(validGraph())
    assert g.name == "summarize"
    assert g.nodes.len == 1
    assert g.nodes[0].kind == "llm"
    assert g.nodes[0].prompt == "Summarize: {{message}}"

  test "accepts llm + router with valid routes":
    let graph = %*{
      "name": "summarize-translate",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router",
         "inKeys": ["summary"], "outKey": "", "needs": ["llm"],
         "routes": [{"label": "long", "dst": "translate",
                     "when": {"key": "summary", "op": "len_gt", "value": 120}},
                    {"label": "short", "dst": "END"}]},
        {"name": "translate", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Translate to French: {{summary}}"}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes.len == 3
    assert g.nodes[1].kind == "router"
    assert g.nodes[1].routes.len == 2

  test "rejects non-object manifest":
    expect SkillGraphError:
      discard validateSkillGraph(%*"not an object")

  # ---- Optional `tasks` (S1/S2): the tags the skill's agent card carries. ----

  test "carries an optional tasks list verbatim":
    let graph = validGraph()
    graph["tasks"] = %*["research", "brief"]
    check validateSkillGraph(graph).tasks == @["research", "brief"]

  test "accepts an absent tasks list as no tasks":
    check validateSkillGraph(validGraph()).tasks.len == 0

  test "rejects a tasks value that is not an array of non-empty strings":
    for bad in [%*"research", %*5, %*[1], %*[""]]:
      let graph = validGraph()
      graph["tasks"] = bad
      var msg = ""
      try:
        discard validateSkillGraph(graph)
      except SkillGraphError as e:
        msg = e.msg
      check msg.contains("tasks")  # the message names the field

  test "accepts an empty tasks array as no tasks":
    let graph = validGraph()
    graph["tasks"] = %*[]
    check validateSkillGraph(graph).tasks.len == 0

  test "rejects missing name":
    let graph = validGraph()
    graph.delete("name")
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects empty name":
    let graph = validGraph()
    graph["name"] = %""
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects a graph name that is not one safe slug component":
    # GRAPH (OCR slice 1): the graph name becomes a file stem
    # (`<name>.so`, `<name>.nim`, lock and marker files), so a name
    # carrying a separator, a dot run or a control character is a
    # path/code injection, not a name. The accepted charset is the
    # repo's slug rule (`memory_admin` slugPattern, plus `_` and a
    # single-character name, both attested in these tests): lowercase
    # letters, digits, `-`/`_` after a leading letter or digit.
    for bad in ["../evil", "a/b", "a\\b", "..", "a..b", "evil\nname",
                "evil\rname", "has space", "Upper", "-leading", "_leading",
                "semi;colon", "quo\"te"]:
      let graph = validGraph()
      graph["name"] = %bad
      var msg = ""
      try:
        discard validateSkillGraph(graph)
      except SkillGraphError as e:
        msg = e.msg
      assert msg.contains("slug"), "accepted graph name " & $(%bad) & ": " & msg

  test "rejects a node name that is not one safe slug component":
    # Node names land in generated Nim literals and route edges; the
    # same charset rule as the graph name, pinned here so a rename
    # cannot smuggle a separator or newline past the boundary.
    for bad in ["../evil", "a/b", "bad\nname", "bad\rname", "has space",
                "quo\"te"]:
      let graph = validGraph()
      graph["nodes"][0]["name"] = %bad
      var msg = ""
      try:
        discard validateSkillGraph(graph)
      except SkillGraphError as e:
        msg = e.msg
      assert msg.contains("slug"), "accepted node name " & $(%bad) & ": " & msg

  test "rejects wrong abi":
    let graph = validGraph()
    graph["abi"] = %2
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects missing nodes":
    let graph = validGraph()
    graph.delete("nodes")
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects empty nodes":
    let graph = validGraph()
    graph["nodes"] = %*[]
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects tool kind":
    let graph = validGraph()
    graph["nodes"][0]["kind"] = %"tool"
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects agent kind":
    let graph = validGraph()
    graph["nodes"][0]["kind"] = %"agent"
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects unknown kind":
    let graph = validGraph()
    graph["nodes"][0]["kind"] = %"bogus"
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects needs tool":
    let graph = validGraph()
    graph["nodes"][0]["needs"] = %*["tool"]
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects needs fetch":
    let graph = validGraph()
    graph["nodes"][0]["needs"] = %*["fetch"]
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects llm node without prompt":
    let graph = validGraph()
    graph["nodes"][0].delete("prompt")
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects llm node with non-string prompt":
    let graph = validGraph()
    graph["nodes"][0]["prompt"] = %42
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects duplicate node names":
    let graph = validGraph()
    graph["nodes"].add(graph["nodes"][0])
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects node without name":
    let graph = validGraph()
    graph["nodes"][0].delete("name")
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects router without routes":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "route", "kind": "router", "needs": ["llm"], "routes": []}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects route to unknown node":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "needs": ["llm"],
         "routes": [{"label": "go", "dst": "nonexistent"}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects duplicate route labels":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "needs": ["llm"],
         "routes": [{"label": "go", "dst": "END"},
                    {"label": "go", "dst": "summarize"}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects cycle in graph":
    let graph = %*{
      "name": "cyclic",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "a"},
        {"name": "r1", "kind": "router", "inKeys": ["x"], "needs": ["llm"],
         "routes": [{"label": "next", "dst": "b"}]},
        {"name": "b", "kind": "llm", "inKeys": ["x"],
         "outKey": "y", "needs": ["llm"], "prompt": "b"},
        {"name": "r2", "kind": "router", "inKeys": ["y"], "needs": ["llm"],
         "routes": [{"label": "back", "dst": "a"}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects unreachable node":
    let graph = %*{
      "name": "unreachable",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "a"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "done", "dst": "END"}]},
        {"name": "orphan", "kind": "llm", "inKeys": ["x"],
         "outKey": "y", "needs": ["llm"], "prompt": "orphan"}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "accepts END route":
    # A router may end the run on an END route, but the graph must still have
    # answered: the llm node writes `reply` itself, so a router declared last
    # cannot leave the run silent (S18).
    let graph = %*{
      "name": "simple",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"], "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [{"label": "done", "dst": "END"}]}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes.len == 2
    assert g.nodes[0].outKey == "reply"
    assert g.nodes[1].routes[0].dst == "END"

  test "accepts routes with when conditions":
    # The llm node writes `reply` so this router-ending graph can answer (S18).
    let graph = %*{
      "name": "cond",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"], "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [
           {"label": "long", "dst": "END",
            "when": {"key": "reply", "op": "len_gt", "value": 120}},
           {"label": "has_error", "dst": "END",
            "when": {"key": "reply", "op": "contains", "value": "error"}},
           {"label": "short", "dst": "END"}]}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes[1].routes[0].hasWhen
    assert g.nodes[1].routes[0].condKey == "reply"
    assert g.nodes[1].routes[0].condOp == "len_gt"
    assert g.nodes[1].routes[0].condInt == 120
    assert g.nodes[1].routes[1].condOp == "contains"
    assert g.nodes[1].routes[1].condStr == "error"
    assert not g.nodes[1].routes[2].hasWhen

  test "accepts eq and len_lt conditions":
    # The llm node writes `reply` so this router-ending graph can answer (S18).
    let graph = %*{
      "name": "cond2",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"], "prompt": "a: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [
           {"label": "yes", "dst": "END",
            "when": {"key": "reply", "op": "eq", "value": "yes"}},
           {"label": "tiny", "dst": "END",
            "when": {"key": "reply", "op": "len_lt", "value": 10}},
           {"label": "other", "dst": "END"}]}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes[1].routes[0].condStr == "yes"
    assert g.nodes[1].routes[1].condInt == 10

  test "rejects two routes without when":
    let graph = %*{
      "name": "twocatchall",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [
           {"label": "first", "dst": "END"},
           {"label": "second", "dst": "END"}]}
      ]
    }
    var msg = ""
    try:
      discard validateSkillGraph(graph)
    except SkillGraphError as e:
      msg = e.msg
    check msg.len > 0
    check msg.contains("'route'")
    check msg.contains("'first'")
    check msg.contains("'second'")

  test "rejects a no-when route that is not last":
    let graph = %*{
      "name": "midcatchall",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [
           {"label": "catchall", "dst": "END"},
           {"label": "guarded", "dst": "END",
            "when": {"key": "reply", "op": "eq", "value": "yes"}}]}
      ]
    }
    var msg = ""
    try:
      discard validateSkillGraph(graph)
    except SkillGraphError as e:
      msg = e.msg
    check msg.len > 0
    check msg.contains("'route'")
    check msg.contains("'catchall'")

  test "accepts one trailing no-when route":
    let graph = %*{
      "name": "onecatchall",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [
           {"label": "guarded", "dst": "END",
            "when": {"key": "reply", "op": "eq", "value": "yes"}},
           {"label": "catchall", "dst": "END"}]}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes[1].routes[0].hasWhen
    assert not g.nodes[1].routes[1].hasWhen

  test "rejects router without llm need":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": [],
         "routes": [{"label": "done", "dst": "END"}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects when with unknown op":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "go", "dst": "END",
                     "when": {"key": "x", "op": "regex", "value": ".*"}}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects when with wrong value type for len_gt":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "go", "dst": "END",
                     "when": {"key": "x", "op": "len_gt", "value": "big"}}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects when with wrong value type for contains":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "go", "dst": "END",
                     "when": {"key": "x", "op": "contains", "value": 5}}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects when with empty key":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "go", "dst": "END",
                     "when": {"key": "", "op": "len_gt", "value": 5}}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects when that is not an object":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "go", "dst": "END", "when": "len_gt"}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects when missing op":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "go", "dst": "END",
                     "when": {"key": "x", "value": 5}}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects when missing value":
    let graph = %*{
      "name": "bad",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "x"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "go", "dst": "END",
                     "when": {"key": "x", "op": "len_gt"}}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  # ---- Data flow (T1c / S9): a graph must be coherent, not just shaped. ----

  test "rejects prompt placeholder that is not an inKey":
    let graph = validGraph()
    graph["nodes"][0]["prompt"] = %"Summarize: {{sumary}}"
    var msg = ""
    try:
      discard validateSkillGraph(graph)
    except SkillGraphError as e:
      msg = e.msg
    check msg.contains("summarize")   # names the node
    check msg.contains("sumary")      # names the key

  test "rejects message placeholder when message is not declared in inKeys":
    let graph = %*{
      "name": "doc",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["mem_text"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "accepts message and mem_text placeholders when declared in inKeys":
    let graph = %*{
      "name": "memo",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm",
         "inKeys": ["message", "mem_text"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Memory: {{mem_text}} Message: {{message}}"}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes[0].prompt == "Memory: {{mem_text}} Message: {{message}}"

  test "rejects prompt placeholder for a produced key not declared in inKeys":
    let graph = %*{
      "name": "undeclared",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "a"},
        {"name": "b", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"], "prompt": "Use {{x}}"}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "accepts inKey produced by an earlier node":
    let graph = %*{
      "name": "chain",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "b", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Translate: {{summary}}"}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes.len == 2

  test "rejects inKey that no earlier node produces":
    let graph = validGraph()
    graph["nodes"][0]["inKeys"] = %*["summary"]
    graph["nodes"][0]["prompt"] = %"Summarize: {{summary}}"
    var msg = ""
    try:
      discard validateSkillGraph(graph)
    except SkillGraphError as e:
      msg = e.msg
    check msg.contains("summarize")   # names the node
    check msg.contains("'summary'")   # names the key

  test "rejects inKey produced only by a later node":
    let graph = %*{
      "name": "backwards",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Summarize: {{summary}}"},
        {"name": "b", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Produce: {{message}}"}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects router inKey that no earlier node produces":
    let graph = %*{
      "name": "badrouter",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "a"},
        {"name": "route", "kind": "router", "inKeys": ["missing"],
         "needs": ["llm"],
         "routes": [{"label": "done", "dst": "END"}]}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  test "rejects inKey produced only on a sibling branch":
    # `b` runs only on the "b" route; `d` is reached through "c", so a
    # run may reach `d` without `b` ever writing `y`. Declaration order
    # alone would accept this; the edge model must not.
    let graph = %*{
      "name": "siblings",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "a"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [{"label": "left", "dst": "b",
                      "when": {"key": "x", "op": "contains",
                               "value": "left"}},
                    {"label": "right", "dst": "c",
                     "when": {"key": "x", "op": "contains",
                              "value": "right"}}]},
        {"name": "b", "kind": "llm", "inKeys": ["message"],
         "outKey": "y", "needs": ["llm"], "prompt": "b"},
        {"name": "r2", "kind": "router", "inKeys": ["message"],
         "needs": ["llm"],
         "routes": [{"label": "done", "dst": "END"}]},
        {"name": "c", "kind": "llm", "inKeys": ["x"],
         "outKey": "z", "needs": ["llm"], "prompt": "c {{x}}"},
        {"name": "d", "kind": "llm", "inKeys": ["y"],
         "outKey": "reply", "needs": ["llm"], "prompt": "{{y}}"}
      ]
    }
    expect SkillGraphError:
      discard validateSkillGraph(graph)

  # ---- Answerability (S18): a graph that can never answer is refused. ----
  #
  # `pluginRunHeadless` answers `state["reply"]`, and the generator writes
  # that key only for the LAST declared node when it is an llm node — or for
  # any llm node that declares `outKey: "reply"` itself. A graph whose last
  # declared node is a router therefore validates, compiles, installs and
  # answers nothing on every turn, so the loop falls back to text forever.
  # That must be refused here, not discovered in production.

  test "rejects a graph whose last declared node is a router":
    let graph = %*{
      "name": "silent",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["summary"],
         "needs": ["llm"],
         "routes": [{"label": "done", "dst": "END"}]}
      ]
    }
    var msg = ""
    try:
      discard validateSkillGraph(graph)
    except SkillGraphError as e:
      msg = e.msg
    # Refused, and the message names the rule rather than just "invalid":
    # the offending node, why it cannot answer, and what to change.
    check msg.len > 0
    check msg.contains("'route'")   # names the last declared node
    check msg.contains("router")    # names why nothing writes reply
    check msg.contains("reply")     # names the key that would be missing
    check msg.contains("llm")       # names the remedy

  test "rejects a graph with no llm node at all":
    # Triangulation: nothing but a router validates structurally (its fallback
    # is an LLM call, so needs [\"llm\"] is satisfied), yet no llm node exists
    # to write reply — the run could never answer.
    let graph = %*{
      "name": "router-only",
      "abi": 1,
      "nodes": [
        {"name": "route", "kind": "router", "needs": ["llm"],
         "routes": [{"label": "done", "dst": "END"}]}
      ]
    }
    var msg = ""
    try:
      discard validateSkillGraph(graph)
    except SkillGraphError as e:
      msg = e.msg
    check msg.contains("reply")

  test "accepts a graph whose last declared node is an llm node":
    # The ordinary shape: the last llm node carries the run's answer.
    let graph = %*{
      "name": "plain",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "translate", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Translate: {{summary}}"}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes[^1].kind == "llm"
    assert g.nodes[^1].name == "translate"

  test "accepts a router-ending graph when an llm node writes reply":
    # A router may be declared last as long as some llm node already
    # declared `outKey: "reply"` — the run has answered before it branches.
    let graph = %*{
      "name": "explicit-reply",
      "abi": 1,
      "nodes": [
        {"name": "answer", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Answer: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [{"label": "done", "dst": "END"}]}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes[^1].kind == "router"
    assert g.nodes[0].outKey == "reply"

  # ---- Semantic rules (S3): closed-vocab reasons, checked last. ----
  #
  # Structure and data flow above are not enough: a graph can be well
  # shaped yet useless — every llm prompt ignoring the user's message,
  # or a node writing a key nobody reads. These two rules refuse those
  # graphs with a reason naming the rule and the offending fact (the
  # node and its key), and `skillGraphProblems` collects every reason.

  test "rejects a graph where no llm prompt reads message":
    # `mem_text` is a declared inKey and produces no other complaint:
    # only the message rule can refuse this graph.
    let graph = %*{
      "name": "memo-only",
      "abi": 1,
      "nodes": [
        {"name": "answer", "kind": "llm", "inKeys": ["mem_text"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Memory: {{mem_text}}"}
      ]
    }
    var msg = ""
    try:
      discard validateSkillGraph(graph)
    except SkillGraphError as e:
      msg = e.msg
    check msg.len > 0
    check msg.contains("message")   # names the rule and the missing read

  test "rejects an outKey that is neither reply nor read by any other node":
    let graph = %*{
      "name": "dead-key",
      "abi": 1,
      "nodes": [
        {"name": "answer", "kind": "llm", "inKeys": ["message"],
         "outKey": "question", "needs": ["llm"],
         "prompt": "Ask: {{message}}"}
      ]
    }
    var msg = ""
    try:
      discard validateSkillGraph(graph)
    except SkillGraphError as e:
      msg = e.msg
    check msg.len > 0
    check msg.contains("'answer'")    # names the node
    check msg.contains("'question'")  # names the dead key

  test "accepts an outKey read by a later node":
    let graph = %*{
      "name": "chain-semantic",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "translate", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Translate: {{summary}}"}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes[0].outKey == "summary"
    assert g.nodes[1].outKey == "reply"

  test "accepts outKey reply on a single llm node":
    let graph = %*{
      "name": "direct",
      "abi": 1,
      "nodes": [
        {"name": "answer", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Answer: {{message}}"}
      ]
    }
    let g = validateSkillGraph(graph)
    assert g.nodes[0].outKey == "reply"

  test "skillGraphProblems returns every semantic reason, not only the first":
    # Violates both semantic rules at once: no prompt reads `message`
    # and `question` is written but read by nobody. The collector must
    # name both — a redraft loop fed only the first reason would fix
    # one and re-ask blind to the other.
    let graph = %*{
      "name": "both-wrong",
      "abi": 1,
      "nodes": [
        {"name": "answer", "kind": "llm", "inKeys": ["mem_text"],
         "outKey": "question", "needs": ["llm"],
         "prompt": "Memory: {{mem_text}}"}
      ]
    }
    let problems = skillGraphProblems(graph)
    check problems.len == 2
    check problems.join("\n").contains("message")
    check problems.join("\n").contains("'question'")
    check problems.join("\n").contains("'answer'")

  test "skillGraphProblems returns no reasons for a valid graph":
    check skillGraphProblems(validGraph()).len == 0

  test "skillGraphProblems returns exactly one reason for a structural failure":
    # Structural/existing validation still reports first-failure-only:
    # one reason, the validator's own message, never a semantic list.
    let graph = validGraph()
    graph["nodes"][0]["kind"] = %"tool"
    let problems = skillGraphProblems(graph)
    check problems.len == 1
    check problems[0].contains("tool")

suite "tool nodes (S9)":

  proc toolGraph(tool: string, needs: seq[string] = @["tool"],
      outKey = "summary", argsQuery = "{{message}}",
      inKeys: seq[string] = @["message"]): JsonNode =
    %*{"name": "lookup", "abi": 1, "nodes": [
      {"name": "search", "kind": "tool", "tool": tool,
       "args": {"query": argsQuery}, "inKeys": inKeys,
       "outKey": outKey, "needs": needs},
      {"name": "answer", "kind": "llm", "inKeys": ["message", "summary"],
       "outKey": "reply", "needs": ["llm"],
       "prompt": "Summarize {{summary}} about {{message}}"}]}

  test "a tool node in the worker catalog validates":
    discard validateSkillGraph(toolGraph("search_web"))
    discard validateSkillGraph(toolGraph("gmail_read"))
    # S16: self_inventory joins the catalog under the same rules.
    discard validateSkillGraph(toolGraph("self_inventory"))
    # S19: engram_mem_search joins under the same rules.
    discard validateSkillGraph(toolGraph("engram_mem_search"))
    # S20: list_events joins via the ICS home variant.
    discard validateSkillGraph(toolGraph("list_events"))
    # S21: github_read joins, gated at runtime on ghEnabled.
    discard validateSkillGraph(toolGraph("github_read"))
    # S22: gitlab_read joins, gated at runtime on settings.
    discard validateSkillGraph(toolGraph("gitlab_read"))
    # S23: browse_navigate joins GET-only, gated on experimental.
    discard validateSkillGraph(toolGraph("browse_navigate"))

  test "a tool outside the worker catalog is refused by name":
    try:
      discard validateSkillGraph(toolGraph("run_graph"))
      check false
    except SkillGraphError as e:
      check e.msg.contains("run_graph")
      check e.msg.contains("catalog")

  test "a tool node must declare the tool need":
    try:
      discard validateSkillGraph(toolGraph("search_web", needs = @["llm"]))
      check false
    except SkillGraphError as e:
      check e.msg.contains("llm")
      check e.msg.contains("need")

  test "a tool node must write somewhere":
    try:
      discard validateSkillGraph(toolGraph("search_web", outKey = ""))
      check false
    except SkillGraphError as e:
      check e.msg.contains("outKey")

  test "args placeholders must be declared inKeys":
    try:
      discard validateSkillGraph(toolGraph("search_web",
        argsQuery = "{{mem_text}}"))
      check false
    except SkillGraphError as e:
      check e.msg.contains("mem_text")

  test "a graph whose only node is a tool writing reply validates":
    let graph = %*{"name": "onlytool", "abi": 1, "nodes": [
      {"name": "search", "kind": "tool", "tool": "search_web",
       "args": {"query": "{{message}}"}, "inKeys": ["message"],
       "outKey": "reply", "needs": ["tool"]}]}
    discard validateSkillGraph(graph)

suite "S13a next edges (multi-step branches)":

  proc branchGraph(b2InKeys: seq[string] = @["message"]): JsonNode =
    %*{"name": "branches", "abi": 1, "nodes": [
      {"name": "route", "kind": "router", "inKeys": ["message"],
       "outKey": "", "needs": ["llm"],
       "routes": [{"label": "b1", "dst": "b1_first",
                   "when": {"key": "message", "op": "contains",
                            "value": "cats"}},
                  {"label": "b2", "dst": "b2_first"}]},
      {"name": "b1_first", "kind": "llm", "inKeys": ["message"],
       "outKey": "b1out1", "needs": ["llm"],
       "prompt": "A one {{message}}", "next": "b1_second"},
      {"name": "b1_second", "kind": "llm",
       "inKeys": ["message", "b1out1"], "outKey": "reply",
       "needs": ["llm"], "prompt": "A two {{b1out1}}", "next": "END"},
      {"name": "b2_first", "kind": "llm", "inKeys": b2InKeys,
       "outKey": "b2out1", "needs": ["llm"],
       "prompt": "B one {{" & b2InKeys[0] & "}}", "next": "b2_second"},
      {"name": "b2_second", "kind": "llm",
       "inKeys": ["message", "b2out1"], "outKey": "reply",
       "needs": ["llm"], "prompt": "B two {{b2out1}}", "next": "END"}]}

  test "multi-step branches chained by next validate":
    let graph = validateSkillGraph(branchGraph())
    assert graph.nodes.len == 5
    assert graph.nodes[1].next == "b1_second"
    assert graph.nodes[2].next == "END"

  test "a router declaring next is refused (routes are its edges)":
    var g = branchGraph()
    g["nodes"][0]["next"] = %"b2_first"
    try:
      discard validateSkillGraph(g)
      check false
    except SkillGraphError as e:
      check e.msg.contains("next")

  test "next naming an unknown node is refused":
    var g = branchGraph()
    g["nodes"][1]["next"] = %"nosuch"
    try:
      discard validateSkillGraph(g)
      check false
    except SkillGraphError as e:
      check e.msg.contains("next") and e.msg.contains("nosuch")

  test "a non-string next is refused":
    var g = branchGraph()
    g["nodes"][1]["next"] = %5
    try:
      discard validateSkillGraph(g)
      check false
    except SkillGraphError as e:
      check e.msg.contains("next")

  test "branch isolation: b2 cannot read a key b1 writes":
    # Post-router adjacency is the explicit next chain only — b2's
    # upstream is the router, never b1's last node.
    try:
      discard validateSkillGraph(branchGraph(b2InKeys = @["b1out1"]))
      check false
    except SkillGraphError as e:
      check e.msg.contains("b1out1")

suite "S13a next edges (multi-step branches) cont":

  test "the skill tool catalog matches the worker subset registry":
    # Drift pin: skillToolNames must stay exactly the names
    # buildWorkerTools can bind (gmail enabled, so the read pair is in).
    # S16: self_inventory is in both; run_graph/list_events in neither.
    # S19: engram_mem_search is conditional on a filtered connection,
    # so the registry side binds it from a supplied search tool.
    let reg = buildWorkerTools(getTempDir(), true,
    mcpTools = @[Tool(name: "engram_mem_search", description: "fake")],
    ghEnabled = true, settings = Settings(gitlabTool: true,
      experimental: true))
    var names: seq[string] = @[]
    for t in reg.tools:
      names.add(t.name)
    names.sort()
    var catalog = skillToolNames
    catalog.sort()
    check "self_inventory" in catalog
    check "engram_mem_search" in catalog
    check "run_graph" notin catalog
    check "list_events" in catalog
    check catalog == names
