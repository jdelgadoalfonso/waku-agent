## Skill distillation core (experiment): step signatures from trace
## events and consensus clustering over successful executions.
##
## All fixtures are synthetic event objects: real trace excerpts must
## never be committed (they carry user text and tool outputs), and
## the core must be testable without a home full of traces.

import std/json
import std/strutils
import std/unittest

import ../src/graph/skilldistill
import ../src/graph/skillgraph
import ../src/wire  # jget

proc llmEv(): JsonNode = %*{"type": "llm", "iteration": 1}
proc toolEv(name: string, ok = true): JsonNode =
  %*{"type": "tool", "tool": name, "ok": ok, "args": {"q": "secret-value"}}
proc delEv(target: string): JsonNode =
  %*{"type": "delegation", "target": target}
proc noiseEv(): JsonNode = %*{"type": "node_start", "node": "triage"}

suite "skill distillation signatures":

  test "llm, tool and delegation events become steps; the rest is ignored":
    let steps = executionSteps(@[noiseEv(), llmEv(), toolEv("gmail_read"),
      delEv("plugin:greeter"), noiseEv()])
    assert steps.len == 3
    assert steps[0].kind == skLlm
    assert steps[1].kind == skTool and steps[1].name == "gmail_read"
    assert steps[2].kind == skDelegate and steps[2].name == "plugin:greeter"

  test "consecutive llm iterations collapse into one step":
    let steps = executionSteps(@[llmEv(), llmEv(), toolEv("x"), llmEv(), llmEv()])
    assert steps.len == 3
    assert signatureOf(steps) == "llm>tool:x>llm"

  test "signatures never carry argument or output values":
    let steps = executionSteps(@[llmEv(), toolEv("gmail_read")])
    assert signatureOf(steps) == "llm>tool:gmail_read"
    assert "secret-value" notin signatureOf(steps)

  test "delegate-only and llm-only procedures sign distinctly":
    let a = executionSteps(@[llmEv(), delEv("gather")])
    let b = executionSteps(@[llmEv(), llmEv()])
    assert signatureOf(a) == "llm>delegate:gather"
    assert signatureOf(b) == "llm"

suite "skill distillation harvest filter":

  test "an unreplied execution does not vote":
    let (ok, _) = executionRecord("s", @[llmEv()], replied = false)
    assert not ok

  test "a worker error anywhere in the window does not vote":
    let events = @[llmEv(), %*{"type": "worker_error", "agent": "plugin:x"}]
    let (ok, _) = executionRecord("s", events, replied = true)
    assert not ok

  test "a failed tool step does not vote":
    let events = @[llmEv(), toolEv("gmail_read", ok = false), llmEv()]
    let (ok, _) = executionRecord("s", events, replied = true)
    assert not ok

  test "a replied execution with no loop steps does not vote":
    # Found by the first real-trace run: a step-free replied turn
    # signed "" and would have clustered with every other step-free
    # turn — consensus about nothing.
    let (ok, _) = executionRecord("s", @[noiseEv()], replied = true)
    assert not ok

  test "a clean replied execution records skill, steps and signature":
    let (ok, rec) = executionRecord("greeter",
      @[llmEv(), llmEv()], replied = true)
    assert ok
    assert rec.skill == "greeter"
    assert rec.signature == "llm"
    assert rec.steps.len == 1

suite "skill distillation consensus":

  proc rec(skill: string, events: seq[JsonNode]): ExecutionRecord =
    let (ok, r) = executionRecord(skill, events, replied = true)
    assert ok
    r

  test "two identical successes form a consensus cluster; a divergent one does not":
    let execs = @[
      rec("greeter", @[llmEv(), toolEv("self_inventory"), llmEv()]),
      rec("greeter", @[llmEv(), llmEv(), toolEv("self_inventory"), llmEv()]),
      rec("greeter", @[llmEv(), delEv("gather")]),
    ]
    let clusters = consensusClusters(execs)
    assert clusters.len == 1
    assert clusters[0].skill == "greeter"
    assert clusters[0].count == 2
    assert clusters[0].signature == "llm>tool:self_inventory>llm"
    assert hasToolSteps(clusters[0].steps)

  test "the same signature under different skills does not merge":
    let execs = @[
      rec("alpha", @[llmEv()]),
      rec("beta", @[llmEv(), llmEv()]),
    ]
    assert consensusClusters(execs).len == 0

  test "clusters sort by count descending, then skill, then signature":
    let execs = @[
      rec("beta", @[llmEv()]),
      rec("beta", @[llmEv()]),
      rec("alpha", @[llmEv(), delEv("gather")]),
      rec("alpha", @[llmEv(), delEv("gather")]),
      rec("alpha", @[llmEv(), delEv("gather")]),
    ]
    let clusters = consensusClusters(execs)
    assert clusters.len == 2
    assert clusters[0].skill == "alpha" and clusters[0].count == 3
    assert clusters[1].skill == "beta" and clusters[1].count == 2

  test "a tool-free consensus reports no tool steps":
    let execs = @[rec("greeter", @[llmEv()]), rec("greeter", @[llmEv(), llmEv()])]
    let clusters = consensusClusters(execs)
    assert clusters.len == 1
    assert not hasToolSteps(clusters[0].steps)

suite "skill distillation consensus -> manifest (S10)":

  proc toolEvA(name: string, args: JsonNode): JsonNode =
    %*{"type": "tool", "tool": name, "ok": true, "args": args}

  proc clusterOf(skill: string, runs: seq[seq[JsonNode]]): ConsensusCluster =
    var execs: seq[ExecutionRecord] = @[]
    for events in runs:
      let (ok, r) = executionRecord(skill, events, replied = true)
      assert ok
      execs.add(r)
    let clusters = consensusClusters(execs)
    assert clusters.len == 1
    clusters[0]

  test "step descriptors carry arg key names, never values":
    let steps = executionSteps(@[toolEvA("search_web", %*{"query": "secret", "n": 3})])
    assert steps[0].argKeys == @["n", "query"]
    assert "secret" notin signatureOf(steps)

  test "an llm-only consensus becomes one reply node reading message":
    let c = clusterOf("greeter", @[@[llmEv()], @[llmEv(), llmEv()]])
    let (ok, manifest, problems) = consensusToManifest(c,
      tasks = @["greet"], prompts = @["Greet the user by name."])
    assert ok and problems.len == 0
    assert manifest.jget("name").getStr() == "greeter"
    assert manifest.jget("tasks") == %*["greet"]
    let nodes = manifest.jget("nodes")
    assert nodes.len == 1
    assert nodes[0].jget("kind").getStr() == "llm"
    assert nodes[0].jget("outKey").getStr() == "reply"
    assert nodes[0].jget("inKeys") == %*["message"]
    assert "Greet the user by name." in nodes[0].jget("prompt").getStr()
    assert "{{message}}" in nodes[0].jget("prompt").getStr()
    discard validateSkillGraph(manifest)

  test "llm > subset tool > llm emits tool args from the previous outKey":
    let run = @[llmEv(), toolEvA("search_web", %*{"query": "secret-value"}), llmEv()]
    let c = clusterOf("lookup-skill", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c,
      prompts = @["Plan the search.", "Answer from the results."])
    assert ok and problems.len == 0
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[0].jget("outKey").getStr() == "out1"
    assert nodes[1].jget("kind").getStr() == "tool"
    assert nodes[1].jget("tool").getStr() == "search_web"
    assert nodes[1].jget("args") == %*{"query": "{{out1}}"}
    assert nodes[1].jget("inKeys") == %*["out1"]
    assert nodes[1].jget("outKey").getStr() == "out2"
    assert nodes[1].jget("needs") == %*["tool"]
    assert nodes[2].jget("outKey").getStr() == "reply"
    assert "Plan the search." in nodes[0].jget("prompt").getStr()
    assert "Answer from the results." in nodes[2].jget("prompt").getStr()
    assert "secret-value" notin $manifest
    discard validateSkillGraph(manifest)

  test "consensus arg keys are the intersection across executions":
    let c = clusterOf("lookup-skill", @[
      @[llmEv(), toolEvA("search_web", %*{"query": "a", "id": "b"}), llmEv()],
      @[llmEv(), toolEvA("search_web", %*{"query": "c"}), llmEv()]])
    let (ok, manifest, _) = consensusToManifest(c)
    assert ok
    assert manifest.jget("nodes")[1].jget("args") == %*{"query": "{{out1}}"}

  test "a first-step tool reads the user message":
    let run = @[toolEvA("search_web", %*{"query": "x"}), llmEv()]
    let c = clusterOf("lookup-skill", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok and problems.len == 0
    let nodes = manifest.jget("nodes")
    assert nodes[0].jget("args") == %*{"query": "{{message}}"}
    assert nodes[0].jget("inKeys") == %*["message"]
    discard validateSkillGraph(manifest)

  test "a loop-only tool step refuses with the tool named":
    let run = @[llmEv(), toolEv("self_inventory"), llmEv()]
    let c = clusterOf("greeter", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert not ok
    assert manifest.kind == JObject and manifest.len == 0
    assert problems.len == 1
    assert "self_inventory" in problems[0]

  test "a delegation step refuses with the target named":
    let run = @[llmEv(), delEv("gather")]
    let c = clusterOf("greeter", @[run, run])
    let (ok, _, problems) = consensusToManifest(c)
    assert not ok
    assert problems.len == 1
    assert "gather" in problems[0]

  test "every blocking step is reported, not only the first":
    let run = @[llmEv(), toolEv("run_graph"), delEv("gather")]
    let c = clusterOf("greeter", @[run, run])
    let (ok, _, problems) = consensusToManifest(c)
    assert not ok
    assert problems.len == 2

  test "an empty cluster refuses instead of emitting an empty graph":
    let (ok, _, problems) = consensusToManifest(
      ConsensusCluster(skill: "greeter", signature: "", steps: @[], count: 2))
    assert not ok
    assert problems.len == 1
