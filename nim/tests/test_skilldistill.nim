## Skill distillation core (experiment): step signatures from trace
## events and consensus clustering over successful executions.
##
## All fixtures are synthetic event objects: real trace excerpts must
## never be committed (they carry user text and tool outputs), and
## the core must be testable without a home full of traces.

import std/json
import std/sequtils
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
    # S17 rescope: the two runs now VARY the query (both closed-shape,
    # both secret-looking) so this pin keeps proving templating and
    # that varying recorded values never reach the manifest. The old
    # identical "secret-value" fixture would now literalize (S17).
    let runA = @[llmEv(), toolEvA("search_web", %*{"query": "secret-value-a"}), llmEv()]
    let runB = @[llmEv(), toolEvA("search_web", %*{"query": "secret-value-b"}), llmEv()]
    let c = clusterOf("lookup-skill", @[runA, runB])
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
    assert "\"secret-value-a\"" notin $manifest
    assert "\"secret-value-b\"" notin $manifest
    discard validateSkillGraph(manifest)

  test "consensus arg keys are the intersection across executions":
    let c = clusterOf("lookup-skill", @[
      @[llmEv(), toolEvA("search_web", %*{"query": "a", "id": "b"}), llmEv()],
      @[llmEv(), toolEvA("search_web", %*{"query": "c"}), llmEv()]])
    let (ok, manifest, _) = consensusToManifest(c)
    assert ok
    assert manifest.jget("nodes")[1].jget("args") == %*{"query": "{{out1}}"}

  test "a first-step tool reads the user message":
    # Varying queries keep this pinning the {{message}} template;
    # the identical-constant first-step shape is pinned in S17 below.
    let runA = @[toolEvA("search_web", %*{"query": "x"}), llmEv()]
    let runB = @[toolEvA("search_web", %*{"query": "y"}), llmEv()]
    let c = clusterOf("lookup-skill", @[runA, runB])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok and problems.len == 0
    let nodes = manifest.jget("nodes")
    assert nodes[0].jget("args") == %*{"query": "{{message}}"}
    assert nodes[0].jget("inKeys") == %*["message"]
    discard validateSkillGraph(manifest)

  test "a loop-only tool step refuses with the tool named":
    let run = @[llmEv(), toolEv("run_graph"), llmEv()]
    let c = clusterOf("greeter", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert not ok
    assert manifest.kind == JObject and manifest.len == 0
    assert problems.len == 1
    assert "run_graph" in problems[0]

  test "llm > tool:self_inventory > llm translates (S16, the stage-B shape)":
    # S16: self_inventory joins the worker subset catalog, so the
    # signature stage B falsified live now translates through the
    # same catalog route as every subset tool — no separate list.
    # Varying sections (S17 rescope, as above): templating stays
    # pinned and neither recorded value may appear.
    let runA = @[llmEv(), toolEvA("self_inventory", %*{"section": "secret-value-a"}), llmEv()]
    let runB = @[llmEv(), toolEvA("self_inventory", %*{"section": "secret-value-b"}), llmEv()]
    let c = clusterOf("self-knowledge", @[runA, runB])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("kind").getStr() == "tool"
    assert nodes[1].jget("tool").getStr() == "self_inventory"
    assert nodes[1].jget("args") == %*{"section": "{{out1}}"}
    assert nodes[1].jget("inKeys") == %*["out1"]
    assert nodes[1].jget("needs") == %*["tool"]
    assert "\"secret-value-a\"" notin $manifest
    assert "\"secret-value-b\"" notin $manifest
    discard validateSkillGraph(manifest)

  test "llm > tool:engram_mem_search > llm translates (S19)":
    # S19: the filtered MCP search tool joins the catalog, so a
    # recorded memory-search signature translates through the same
    # route. Varying free-text queries template from the previous
    # outKey (S17: spaces never literalize) and neither value may
    # appear in the manifest.
    let runA = @[llmEv(), toolEvA("engram_mem_search", %*{"query": "secret query alpha"}), llmEv()]
    let runB = @[llmEv(), toolEvA("engram_mem_search", %*{"query": "secret query beta"}), llmEv()]
    let c = clusterOf("recall", @[runA, runB])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("tool").getStr() == "engram_mem_search"
    assert nodes[1].jget("args") == %*{"query": "{{out1}}"}
    assert nodes[1].jget("needs") == %*["tool"]
    assert "secret query alpha" notin $manifest
    assert "secret query beta" notin $manifest
    discard validateSkillGraph(manifest)

  test "llm > tool:list_events > llm translates (S20)":
    # S20: the ICS home variant joins the catalog, so a recorded
    # calendar-read signature translates through the same route.
    # Varying windows template from the previous outKey and
    # neither recorded value may appear.
    let runA = @[llmEv(), toolEvA("list_events", %*{"start": "secret start a", "end": "secret end a"}), llmEv()]
    let runB = @[llmEv(), toolEvA("list_events", %*{"start": "secret start b", "end": "secret end b"}), llmEv()]
    let c = clusterOf("brief", @[runA, runB])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("tool").getStr() == "list_events"
    assert nodes[1].jget("args") == %*{"end": "{{out1}}", "start": "{{out1}}"}
    assert nodes[1].jget("needs") == %*["tool"]
    assert "secret start a" notin $manifest
    assert "secret end b" notin $manifest
    discard validateSkillGraph(manifest)

  test "llm > tool:github_read > llm translates, command templated (S21)":
    # "pr list" carries a space, so S17 never literalizes it: the
    # arg templates from the previous outKey like every free-text
    # value, and the recorded command must not appear verbatim.
    let run = @[llmEv(), toolEvA("github_read", %*{"command": "pr list"}), llmEv()]
    let c = clusterOf("review", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("tool").getStr() == "github_read"
    assert nodes[1].jget("args") == %*{"command": "{{out1}}"}
    assert "pr list" notin $manifest
    assert nodes[1].jget("inKeys") == %*["out1"]
    assert nodes[1].jget("needs") == %*["tool"]
    discard validateSkillGraph(manifest)

  test "llm > tool:gitlab_read > llm translates, command templated (S22)":
    let run = @[llmEv(), toolEvA("gitlab_read", %*{"command": "mr list"}), llmEv()]
    let c = clusterOf("review", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("tool").getStr() == "gitlab_read"
    assert nodes[1].jget("args") == %*{"command": "{{out1}}"}
    assert "mr list" notin $manifest
    assert nodes[1].jget("needs") == %*["tool"]
    discard validateSkillGraph(manifest)

  test "llm > tool:browse_navigate > llm translates, url templated (S23)":
    let runA = @[llmEv(), toolEvA("browse_navigate", %*{"url": "https://secret-a.example/x"}), llmEv()]
    let runB = @[llmEv(), toolEvA("browse_navigate", %*{"url": "https://secret-b.example/x"}), llmEv()]
    let c = clusterOf("research", @[runA, runB])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("tool").getStr() == "browse_navigate"
    assert nodes[1].jget("args") == %*{"url": "{{out1}}"}
    assert "secret-a" notin $manifest
    assert "secret-b" notin $manifest
    assert nodes[1].jget("needs") == %*["tool"]
    discard validateSkillGraph(manifest)

  test "llm > tool:self_inventory (no args) > llm translates (S16, recorded shape)":
    # The shape stage B recorded live: self_inventory called with
    # no args, so argKeys is empty. The tool node must still
    # declare the previous outKey in inKeys — otherwise that
    # outKey is dead, semanticProblems refuses the manifest, and
    # the S11 propose gate falls through to the model draft.
    let noArgInv = %*{"type": "tool", "tool": "self_inventory",
      "ok": true, "args": newJObject()}
    let run = @[llmEv(), noArgInv, llmEv()]
    let c = clusterOf("self-knowledge", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("args") == %*{}
    assert nodes[1].jget("inKeys") == %*["out1"]
    assert skillGraphProblems(manifest).len == 0
    discard validateSkillGraph(manifest)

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

  test "a tool-only emission the validator refuses comes back not-ok":
    # Gate pin: one no-arg tool step and no llm emits a manifest no
    # node of which reads {{message}} — validator S3 refuses it, so
    # translation must refuse too, naming the reason, never ok=true
    # with an uninstallable manifest.
    let c = clusterOf("tool_only", @[@[toolEvA("self_inventory", %*{})],
      @[toolEvA("self_inventory", %*{})]])
    let (ok, _, problems) = consensusToManifest(c)
    assert not ok
    assert problems.join(" ").contains("must read 'message'"),
      problems.join(" | ")

  test "a foreign prompt placeholder refuses instead of emitting undeclared":
    let c = clusterOf("greeter", @[@[llmEv()], @[llmEv()]])
    let (ok, _, problems) = consensusToManifest(c,
      prompts = @["Use {{mem_text}} in your answer."])
    assert not ok
    assert problems.join(" ").contains("mem_text"), problems.join(" | ")

  test "a non-slug skill name refuses at emission, not later":
    let c = clusterOf("Bad Name", @[@[llmEv()], @[llmEv()]])
    let (ok, _, problems) = consensusToManifest(c)
    assert not ok
    assert problems.join(" ").contains("slug"), problems.join(" | ")

  proc toolEvP(name: string, args: JsonNode, output = ""): JsonNode =
    result = %*{"type": "tool", "tool": name, "ok": true}
    result["args"] = args
    if output.len > 0:
      result["output"] = %output

  test "provenance: an arg matching the user message is message-sourced":
    let steps = executionSteps(
      @[toolEvP("github_read", %*{"command": "cats"})],
      message = "search cats please")
    assert steps[0].provArgs.len == 1
    assert steps[0].provArgs[0].key == "command"
    assert steps[0].provArgs[0].src == psMessage
    assert steps[0].provArgs[0].step == -1

  test "provenance: an arg from a prior tool output is output-sourced":
    let steps = executionSteps(@[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"},
        "hit cats-42 from the index"),
      toolEvP("gmail_read", %*{"id": "cats-42"})])
    assert steps.len == 3
    assert steps[2].provArgs.len == 1
    assert steps[2].provArgs[0].key == "id"
    assert steps[2].provArgs[0].src == psStepOutput
    assert steps[2].provArgs[0].step == 1

  test "provenance: an arg copied from a prior tool's args is arg-sourced":
    let steps = executionSteps(@[
      toolEvP("search_web", %*{"query": "cats-42"}, "irrelevant"),
      toolEvP("gmail_read", %*{"id": "cats-42"})])
    assert steps[1].provArgs.len == 1
    assert steps[1].provArgs[0].src == psStepArg
    assert steps[1].provArgs[0].step == 0

  test "provenance: an arg in a prior llm excerpt is llm-text-sourced":
    let steps = executionSteps(@[
      %*{"type": "llm", "reply_excerpt": "the access code is felix-99 ok"},
      toolEvP("verify_code", %*{"code": "felix-99"})])
    assert steps.len == 2
    assert steps[1].provArgs.len == 1
    assert steps[1].provArgs[0].src == psStepLlmText
    assert steps[1].provArgs[0].step == 0

  test "provenance: an unmatched arg carries no entry and keeps its literal candidate":
    let steps = executionSteps(
      @[toolEvP("search_web", %*{"section": "all"})],
      message = "do the thing")
    assert steps[0].provArgs.len == 0
    assert steps[0].litArgs.len == 1
    assert steps[0].litArgs[0].key == "section"

  proc recOf(skill, message: string,
      events: seq[JsonNode]): ExecutionRecord =
    let steps = executionSteps(events, message)
    ExecutionRecord(skill: skill, steps: steps,
      signature: signatureOf(steps), message: message)

  test "provenance fold: a unanimous source survives consensus and taints":
    let runA = recOf("reader", "", @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"},
        "hit cats-42 from the index"),
      toolEvP("gmail_read", %*{"id": "cats-42"})])
    let runB = recOf("reader", "", @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"},
        "another hit cats-42 here"),
      toolEvP("gmail_read", %*{"id": "cats-42"})])
    let clusters = consensusClusters(@[runA, runB])
    assert clusters.len == 1
    assert clusters[0].steps[2].provArgs.len == 1
    assert clusters[0].steps[2].provArgs[0].src == psStepOutput
    assert clusters[0].steps[2].provArgs[0].step == 1
    assert "id" in clusters[0].argTaints[2]

  test "provenance fold: disagreeing sources drop the entry but keep the taint":
    let runA = recOf("reader", "find cats-42 now", @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"}, "nothing relevant"),
      toolEvP("gmail_read", %*{"id": "cats-42"})])
    let runB = recOf("reader", "find something else", @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"},
        "hit cats-42 from the index"),
      toolEvP("gmail_read", %*{"id": "cats-42"})])
    let clusters = consensusClusters(@[runA, runB])
    assert clusters.len == 1
    assert clusters[0].steps[2].provArgs.len == 0
    assert "id" in clusters[0].argTaints[2]

  test "provenance fold: a source matched in one execution only still taints":
    let runA = recOf("reader", "find cats-42 now", @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"}, "nothing relevant"),
      toolEvP("gmail_read", %*{"id": "cats-42"})])
    let runB = recOf("reader", "unrelated words here", @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"}, "no hits at all"),
      toolEvP("gmail_read", %*{"id": "cats-42"})])
    let clusters = consensusClusters(@[runA, runB])
    assert clusters.len == 1
    assert clusters[0].steps[2].provArgs.len == 0
    assert "id" in clusters[0].argTaints[2]

  test "emission: a constant one execution drew from the message is not literalized":
    # The veto: query=cats in both runs (identical closed-shape
    # constant), but run A took it from the user message — baking
    # it would search cats forever. It templates instead.
    let runA = recOf("seeker", "search cats please",
      @[toolEvP("search_web", %*{"query": "cats"})])
    let runB = recOf("seeker", "unrelated words here",
      @[toolEvP("search_web", %*{"query": "cats"})])
    let clusters = consensusClusters(@[runA, runB])
    assert clusters.len == 1
    let (ok, manifest, problems) = consensusToManifest(clusters[0])
    assert ok, problems.join(" | ")
    assert manifest.jget("nodes")[0].jget("args")["query"].getStr() ==
      "{{message}}"

  test "emission: a unanimous prior-output source templates from that step, not the previous":
    # llm > search > llm > read: legacy templating would read the
    # whole second llm output; provenance points at the search
    # output (step 2's outKey) skipping the intervening llm.
    let evs = @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"}, "cats-42"),
      %*{"type": "llm"},
      toolEvP("gmail_read", %*{"id": "cats-42"})]
    let clusters = consensusClusters(@[recOf("reader", "", evs),
      recOf("reader", "", evs)])
    assert clusters.len == 1
    let (ok, manifest, problems) = consensusToManifest(clusters[0])
    assert ok, problems.join(" | ")
    let read = manifest.jget("nodes")[3]
    assert read.jget("args")["id"].getStr() == "{{out2}}"
    assert "out2" in read.jget("inKeys").mapIt(it.getStr())
    assert "out3" in read.jget("inKeys").mapIt(it.getStr())

  test "emission: a unanimous message source templates from message, not prevOut":
    let evs = @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"}, "nothing relevant"),
      toolEvP("gmail_read", %*{"id": "cats-42"})]
    let clusters = consensusClusters(@[
      recOf("reader", "find cats-42 now", evs),
      recOf("reader", "find cats-42 please", evs)])
    assert clusters.len == 1
    let (ok, manifest, problems) = consensusToManifest(clusters[0])
    assert ok, problems.join(" | ")
    let read = manifest.jget("nodes")[2]
    assert read.jget("args")["id"].getStr() == "{{message}}"
    assert "message" in read.jget("inKeys").mapIt(it.getStr())

  test "emission: a prior-arg source refuses by name, never templates":
    let evs = @[
      toolEvP("search_web", %*{"query": "cats-42"}, "irrelevant"),
      toolEvP("gmail_read", %*{"id": "cats-42"})]
    let clusters = consensusClusters(@[recOf("reader", "", evs),
      recOf("reader", "", evs)])
    assert clusters.len == 1
    let (ok, _, problems) = consensusToManifest(clusters[0])
    assert not ok
    assert problems.join(" ").contains("no manifest node carries"),
      problems.join(" | ")

  test "provenance: an exact prior-arg copy beats a message substring shadow":
    let steps = executionSteps(@[
      toolEvP("search_web", %*{"query": "cats-42"}, "nothing"),
      toolEvP("gmail_read", %*{"id": "cats-42"})],
      message = "find cats-4200 records")
    assert steps[1].provArgs.len == 1
    assert steps[1].provArgs[0].src == psStepArg
    assert steps[1].provArgs[0].exact

  test "provenance: a repeated scalar default is not a prior-arg copy":
    let steps = executionSteps(@[
      toolEvP("search_web", %*{"count": 5}),
      toolEvP("search_web", %*{"count": 5})])
    assert steps[1].provArgs.len == 0

  test "provenance: a substring of a prior arg value is arg-sourced":
    let steps = executionSteps(@[
      toolEvP("search_web", %*{"query": "find cats-42 refund status"}),
      toolEvP("gmail_read", %*{"id": "cats-42"})],
      message = "unrelated words")
    assert steps[1].provArgs.len == 1
    assert steps[1].provArgs[0].src == psStepArg
    assert not steps[1].provArgs[0].exact

  test "provenance: a truncated earlier source makes an unmatched candidate truncated, not constant":
    let steps = executionSteps(@[
      %*{"type": "llm", "reply_excerpt": "long words here",
        "reply_truncated": true},
      toolEvP("search_web", %*{"section": "all"})])
    assert steps[1].provArgs.len == 1
    assert steps[1].provArgs[0].src == psTruncated

  test "provenance: stringified prior args also mark later candidates truncated":
    var ev1 = %*{"type": "tool", "tool": "search_web", "ok": true,
      "args_truncated": true}
    ev1["args"] = %"trimmed args string"
    let steps = executionSteps(@[ev1,
      toolEvP("search_web", %*{"section": "all"})])
    assert steps[1].provArgs.len == 1
    assert steps[1].provArgs[0].src == psTruncated

  test "emission: a truncated-source candidate is never literalized":
    let evs = @[%*{"type": "llm", "reply_excerpt": "long words here",
        "reply_truncated": true},
      toolEvP("search_web", %*{"section": "all"})]
    let clusters = consensusClusters(@[recOf("seeker", "", evs),
      recOf("seeker", "", evs)])
    assert clusters.len == 1
    let (ok, manifest, problems) = consensusToManifest(clusters[0])
    assert ok, problems.join(" | ")
    assert manifest.jget("nodes")[1].jget("args")["section"].getStr() ==
      "{{out1}}"

  test "emission: an id extracted from a prior output refuses by name":
    let evs = @[%*{"type": "llm"},
      toolEvP("search_web", %*{"query": "dogs"}, "hit cats-42 from the index"),
      %*{"type": "llm"},
      toolEvP("gmail_read", %*{"id": "cats-42"})]
    let clusters = consensusClusters(@[recOf("reader", "", evs),
      recOf("reader", "", evs)])
    assert clusters.len == 1
    let (ok, _, problems) = consensusToManifest(clusters[0])
    assert not ok
    assert problems.join(" ").contains("extracted from step 2's output"),
      problems.join(" | ")

suite "skill distillation harvest + body sections (S11)":

  proc hTool(name: string, args: JsonNode, ok = true): JsonNode =
    %*{"type": "tool", "tool": name, "ok": ok, "args": args}

  proc hTurn(stamp: string, mid: seq[JsonNode], reply = "done",
             closed = true): seq[JsonNode] =
    result = @[%*{"type": "turn_start", "turn_id": "t",
      "user_message": "hi"}]
    if stamp.len > 0:
      result[0]["skills"] = %[stamp]
    result.add(mid)
    if closed:
      result.add(%*{"type": "turn_end", "reply": reply})

  proc hEvents(turns: seq[seq[JsonNode]]): seq[JsonNode] =
    for turn in turns:
      result.add(turn)

  let searchRun = @[llmEv(), hTool("search_web", %*{"query": "x"}), llmEv()]

  test "body sections split on ## headings, intro first, blanks dropped":
    let sections = skillBodySections(
      "# Title\nIntro text.\n\n## Plan\nPlan carefully.\n\n## Finish\nFinish neatly.\n")
    assert sections.len == 3
    assert "Intro text." in sections[0]
    assert sections[1].startsWith("## Plan")
    assert "Plan carefully." in sections[1]
    assert sections[2].startsWith("## Finish")

  test "a headingless body is one section; a blank body is none":
    assert skillBodySections("Just do it.") == @["Just do it."]
    assert skillBodySections("  \n\n").len == 0

  test "two attributed successful turns distill into a valid manifest":
    let events = hEvents(@[
      hTurn("greeter@abc123", searchRun),
      hTurn("greeter@abc123", searchRun)])
    let (ok, manifest, problems) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123",
      prompts = @["Plan the search.", "Answer from it."])
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("tool").getStr() == "search_web"
    assert "Plan the search." in nodes[0].jget("prompt").getStr()
    assert "Answer from it." in nodes[2].jget("prompt").getStr()
    discard validateSkillGraph(manifest)

  test "executions of a stale body version never vote":
    let events = hEvents(@[
      hTurn("greeter@oldhash", searchRun),
      hTurn("greeter@oldhash", searchRun)])
    let (ok, _, _) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert not ok

  test "unattributed turns never vote":
    let events = hEvents(@[hTurn("", searchRun), hTurn("", searchRun)])
    let (ok, _, _) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert not ok

  test "an unclosed turn and an empty-reply turn do not vote":
    let events = hEvents(@[
      hTurn("greeter@abc123", searchRun, closed = false),
      hTurn("greeter@abc123", searchRun, reply = ""),
      hTurn("greeter@abc123", searchRun)])
    let (ok, _, _) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert not ok

  test "a turn whose tool call failed does not vote":
    let failedRun = @[llmEv(), hTool("search_web", %*{"query": "x"}, ok = false), llmEv()]
    let events = hEvents(@[
      hTurn("greeter@abc123", failedRun),
      hTurn("greeter@abc123", searchRun)])
    let (ok, _, _) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert not ok

  test "the best translatable cluster wins; untranslatable ones are tried past":
    let loopRun = @[llmEv(), toolEv("run_graph"), llmEv()]
    let events = hEvents(@[
      hTurn("greeter@abc123", loopRun), hTurn("greeter@abc123", loopRun),
      hTurn("greeter@abc123", loopRun),
      hTurn("greeter@abc123", searchRun), hTurn("greeter@abc123", searchRun)])
    let (ok, manifest, _) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert ok
    assert manifest.jget("nodes").len == 3
    assert manifest.jget("nodes")[1].jget("tool").getStr() == "search_web"

  test "a loop-only consensus alone refuses with the tool named":
    let loopRun = @[llmEv(), toolEv("run_graph"), llmEv()]
    let events = hEvents(@[
      hTurn("greeter@abc123", loopRun), hTurn("greeter@abc123", loopRun)])
    let (ok, _, problems) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert not ok
    assert problems.len == 1
    assert "run_graph" in problems[0]

suite "skill distillation subsequence alignment (S12)":

  proc aTool(name: string, args: JsonNode): JsonNode =
    %*{"type": "tool", "tool": name, "ok": true, "args": args}

  proc aToolOut(name: string, args: JsonNode, output: string): JsonNode =
    result = %*{"type": "tool", "tool": name, "ok": true,
      "args": args}
    result["output"] = %output

  proc aTurn(stamp: string, mid: seq[JsonNode]): seq[JsonNode] =
    result = @[%*{"type": "turn_start", "turn_id": "t",
      "user_message": "hi", "skills": [stamp]}]
    result.add(mid)
    result.add(%*{"type": "turn_end", "reply": "done"})

  proc aEvents(runs: seq[seq[JsonNode]], stamp = "greeter@abc123"): seq[JsonNode] =
    for run in runs:
      result.add(aTurn(stamp, run))

  # Three executions carrying a shared
  # llm>search_web>fetch_url>gmail_read>llm candidate. runA and
  # runC are prefix-clean and differ only by an llm step between
  # bound tools, so both support. runB puts gitlab_read inside the
  # bound search-to-fetch gap, so the adjacency rule disqualifies it
  # (support 2: runA + runC). Support must still beat length.
  let runA = @[llmEv(), aTool("search_web", %*{"query": "a"}),
    llmEv(), aTool("fetch_url", %*{"url": "u1"}),
    aTool("gmail_read", %*{"id": "g1"}), llmEv()]
  let runB = @[llmEv(), aTool("search_web", %*{"query": "b"}),
    aTool("gitlab_read", %*{"x": "x"}),
    aTool("fetch_url", %*{"url": "u2"}),
    aTool("gmail_read", %*{"id": "g2"}), llmEv()]
  let runC = @[llmEv(),
    aTool("search_web", %*{"query": "c", "id": "i"}),
    aTool("fetch_url", %*{"url": "u3"}), llmEv(),
    aTool("gmail_read", %*{"id": "g3"}), llmEv()]

  test "alignedClusters ranks by support then tool specificity":
    var execs: seq[ExecutionRecord] = @[]
    for run in @[runA, runB, runC]:
      let (ok, r) = executionRecord("greeter", run, replied = true)
      assert ok
      execs.add(r)
    let clusters = alignedClusters(execs)
    assert clusters.len >= 1
    assert clusters[0].signature ==
      "llm>tool:search_web>tool:fetch_url>tool:gmail_read>llm"
    assert clusters[0].count == 2
    assert clusters[0].steps.len == 5
    assert clusters[0].steps[1].argKeys == @["query"]
    let again = alignedClusters(execs)
    assert again[0].signature == clusters[0].signature
    assert again.len == clusters.len

  test "distillation falls back to the aligned candidate":
    let (ok, manifest, problems) = distilledManifestFor(
      aEvents(@[runA, runB, runC]),
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 5
    assert nodes[1].jget("tool").getStr() == "search_web"
    assert nodes[1].jget("args") == %*{"query": "{{out1}}"}
    discard validateSkillGraph(manifest)

  test "an exact cluster keeps precedence over an aligned candidate":
    let llmOnly = @[llmEv(), llmEv()]
    let (ok, manifest, problems) = distilledManifestFor(
      aEvents(@[runA, runB, runC, llmOnly, llmOnly]),
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert ok, $problems
    assert manifest.jget("nodes").len == 1

  test "aligned rescues when the exact cluster is loop-only":
    let loopRun = @[llmEv(), toolEv("run_graph"), llmEv()]
    # Three prefix-clean supporters with distinct signatures: 3
    # supporters of 5 run window. runC precedes runA so the pairwise
    # LCS tie yields the shared llm>search_web>fetch_url>gmail_read>llm
    # candidate.
    let tailRun = @[llmEv(), aTool("search_web", %*{"query": "t"}),
      llmEv(), aTool("fetch_url", %*{"url": "u4"}), llmEv(),
      aTool("gmail_read", %*{"id": "g4"}), llmEv()]
    let (ok, manifest, problems) = distilledManifestFor(
      aEvents(@[loopRun, loopRun, runC, runA, tailRun]),
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert ok, $problems
    assert manifest.jget("nodes").len == 5
    assert manifest.jget("nodes")[1].jget("tool").getStr() == "search_web"

  test "no shared subsequence of length >= 2 refuses":
    let (ok, _, problems) = distilledManifestFor(
      aEvents(@[@[llmEv()], runA]),
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert not ok
    assert problems.len >= 1
    assert "no consensus" in problems[0]

  proc recOfS12(message: string, run: seq[JsonNode]): ExecutionRecord =
    let steps = executionSteps(run, message)
    ExecutionRecord(skill: "greeter", steps: steps,
      signature: signatureOf(steps), message: message)

  test "alignment: suffix binding rejects tools before the final llm":
    # Under suffix binding the candidate's final llm is the
    # execution's LAST llm, so gmail_search sits inside the bound
    # fetch-to-last-llm gap and disqualifies: support for
    # llm>search_web>fetch_url>llm is goodA + goodB only.
    let bad = @[llmEv(), aTool("search_web", %*{"query": "bad"}),
      aTool("fetch_url", %*{"url": "u"}), llmEv(),
      aTool("gmail_search", %*{"query": "g"}), llmEv()]
    let goodA = @[llmEv(),
      aTool("search_web", %*{"query": "a"}), llmEv(),
      aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let goodB = @[llmEv(),
      aTool("search_web", %*{"query": "b"}), llmEv(),
      aTool("fetch_url", %*{"url": "v"}), llmEv()]
    var execs: seq[ExecutionRecord] = @[]
    for run in @[bad, goodA, goodB]:
      let (ok, r) = executionRecord("greeter", run, replied = true)
      assert ok
      execs.add(r)
    var found = -1
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>tool:fetch_url>llm":
        found = c.count
    assert found == 2

  test "alignment: trailing llm after the last bound tool still supports":
    # S2 applies to tool/delegation-ending candidates too: a trailing
    # llm (the reply) after the last bound tool is tolerated, while a
    # trailing tool after that bound tool disqualifies.
    let goA = @[llmEv(), aTool("search_web", %*{"query": "a"}),
      aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let goB = @[llmEv(), aTool("search_web", %*{"query": "b"}),
      llmEv(), aTool("fetch_url", %*{"url": "v"}), llmEv()]
    let goC = @[llmEv(), aTool("search_web", %*{"query": "c"}),
      llmEv(), aTool("fetch_url", %*{"url": "w"}), llmEv()]
    let badD = @[llmEv(), aTool("search_web", %*{"query": "d"}),
      aTool("fetch_url", %*{"url": "x"}),
      aTool("gmail_search", %*{"query": "h"})]
    var execs: seq[ExecutionRecord] = @[]
    for run in @[goA, goB, goC, badD]:
      let (ok, r) = executionRecord("greeter", run, replied = true)
      assert ok
      execs.add(r)
    var found = -1
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>tool:fetch_url":
        found = c.count
    assert found == 3

  test "alignment: a trailing repeat after the last llm no longer supports":
    # S2 trailing coverage: every tool after the last bound llm is
    # outside the covered procedure, even an identical repeat. The
    # clean supporters use llm-only interior variation (prefix-clean)
    # and still support; repeatTrail carries the trailing repeat and
    # disqualifies, so the candidate survives as two of three.
    let cleanP = @[llmEv(), aTool("search_web", %*{"query": "x1"}),
      llmEv(), aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let cleanQ = @[llmEv(), aTool("search_web", %*{"query": "x1"}),
      llmEv(), aTool("fetch_url", %*{"url": "v"}), llmEv()]
    let repeatTrail = @[llmEv(),
      aTool("search_web", %*{"query": "x1"}),
      aTool("fetch_url", %*{"url": "u"}), llmEv(),
      aTool("search_web", %*{"query": "x1"})]
    var execs: seq[ExecutionRecord] = @[]
    for run in @[cleanP, cleanQ, repeatTrail]:
      let (ok, r) = executionRecord("greeter", run, replied = true)
      assert ok
      execs.add(r)
    var found = -1
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>tool:fetch_url>llm":
        found = c.count
    assert found == 2

  test "alignment: an interior tool or delegation omission never supports":
    proc countFor(runs: seq[seq[JsonNode]]): int =
      var execs: seq[ExecutionRecord] = @[]
      for run in runs:
        let (ok, r) = executionRecord("greeter", run, replied = true)
        assert ok
        execs.add(r)
      for c in alignedClusters(execs):
        if c.signature ==
            "llm>tool:search_web>tool:fetch_url>tool:gmail_read>llm":
          return c.count
      0
    # runB puts gitlab_read inside the bound search-to-fetch gap:
    # support is runA + runC only, never 3. runD puts a delegation
    # inside the bound prefix-llm-to-search gap.
    assert countFor(@[runA, runB, runC]) == 2
    let runD = @[llmEv(), delEv("helper"),
      aTool("search_web", %*{"query": "b"}),
      aTool("fetch_url", %*{"url": "u"}),
      aTool("gmail_read", %*{"id": "g"}), llmEv()]
    assert countFor(@[runA, runD, runC]) == 2

  test "alignment: an llm-only interior gap still supports":
    # Rebuilt without trailing tool rounds (S2): e2 keeps a trailing
    # llm after the bound fetch_url, and e4 starts with a tolerated
    # prefix llm before the bound tools.
    let e2 = @[aTool("search_web", %*{"query": "a"}), llmEv(),
      aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let e3 = @[aTool("search_web", %*{"query": "a"}), llmEv(),
      aTool("fetch_url", %*{"url": "u"})]
    let e4 = @[llmEv(), aTool("search_web", %*{"query": "a"}),
      aTool("fetch_url", %*{"url": "u"})]
    var execs: seq[ExecutionRecord] = @[]
    for run in @[e2, e3, e4]:
      let (ok, r) = executionRecord("greeter", run, replied = true)
      assert ok
      execs.add(r)
    var found = 0
    for c in alignedClusters(execs):
      if c.signature == "tool:search_web>tool:fetch_url":
        found = c.count
    assert found == 3

  test "alignment: taint from an interior-omission execution does not veto":
    let cleanA = @[llmEv(), aTool("search_web", %*{"query": "cats"}),
      llmEv(), aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let cleanC = @[llmEv(), aTool("search_web", %*{"query": "cats"}),
      llmEv(), aTool("fetch_url", %*{"url": "v"}), llmEv()]
    let detourB = @[llmEv(),
      aTool("gmail_search", %*{"query": "g"}),
      aTool("search_web", %*{"query": "cats"}),
      aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let execs = @[recOfS12("unrelated words", cleanA),
      recOfS12("search cats now", detourB),
      recOfS12("unrelated words", cleanC)]
    var found: ConsensusCluster
    var have = false
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>tool:fetch_url>llm":
        found = c
        have = true
    assert have
    let (ok, manifest, problems) = consensusToManifest(found)
    assert ok, problems.join(" | ")
    assert manifest.jget("nodes")[1].jget("args")["query"].getStr() ==
      "cats"

  test "alignment: a fold-distinct repeated tool inside the suffix gap does not support":
    # Clean supporters use llm-only interior variation (prefix-clean,
    # S2). ambA's second search (alpha) sits inside the bound
    # search-to-fetch gap, so it does not support; the literal folds
    # only from the two unambiguous executions (2 of the 3-execution
    # window: still a strict majority).
    let cleanP = @[llmEv(), aTool("search_web", %*{"query": "cats"}),
      llmEv(), aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let cleanQ = @[llmEv(), aTool("search_web", %*{"query": "cats"}),
      llmEv(), aTool("fetch_url", %*{"url": "v"}), llmEv()]
    let ambA = @[llmEv(), aTool("search_web", %*{"query": "cats"}),
      aTool("search_web", %*{"query": "alpha"}),
      aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let execs = @[recOfS12("unrelated words", cleanP),
      recOfS12("unrelated words", cleanQ),
      recOfS12("unrelated words", ambA)]
    var found: ConsensusCluster
    var have = false
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>tool:fetch_url>llm":
        found = c
        have = true
    assert have
    assert found.count == 2
    assert found.steps[1].litArgs.len == 1
    assert found.steps[1].litArgs[0].key == "query"
    assert found.steps[1].litArgs[0].value.getStr() == "cats"

  test "alignment: an identical retry before the bound suffix no longer supports":
    # S2 prefix coverage: any tool/delegation before the first bound
    # step disqualifies, so an identical retry or a delegation prefix
    # no longer supports. The three clean supporters use llm-only
    # interior variation; found is 3 of 5.
    let cleanP = @[llmEv(), aTool("search_web", %*{"query": "x1"}),
      llmEv(), aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let cleanQ = @[llmEv(), aTool("search_web", %*{"query": "x1"}),
      llmEv(), aTool("fetch_url", %*{"url": "v"}), llmEv()]
    let cleanR = @[llmEv(), aTool("search_web", %*{"query": "x1"}),
      llmEv(), aTool("fetch_url", %*{"url": "w"}), llmEv()]
    let retry = @[aTool("search_web", %*{"query": "x1"}), llmEv(),
      aTool("search_web", %*{"query": "x1"}),
      aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let trail = @[delEv("helper"), llmEv(),
      aTool("search_web", %*{"query": "x1"}),
      aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let execs = @[recOfS12("unrelated words", cleanP),
      recOfS12("unrelated words", cleanQ),
      recOfS12("unrelated words", cleanR),
      recOfS12("unrelated words", retry),
      recOfS12("unrelated words", trail)]
    var found = 0
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>tool:fetch_url>llm":
        found = c.count
    assert found == 3

  test "alignment: support must be a strict majority of the window":
    proc majorityCount(runs: seq[seq[JsonNode]]): int =
      var execs: seq[ExecutionRecord] = @[]
      for run in runs:
        let (ok, r) = executionRecord("greeter", run, replied = true)
        assert ok
        execs.add(r)
      for c in alignedClusters(execs):
        if c.signature ==
            "llm>tool:search_web>tool:fetch_url>tool:gmail_read>llm":
          return c.count
      0
    let gmailRun = @[llmEv(), aTool("gmail_search", %*{"query": "g"}),
      llmEv()]
    let fetchRun = @[llmEv(), aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let searchRun = @[llmEv(), aTool("search_web", %*{"query": "e"}),
      llmEv(), aTool("fetch_url", %*{"url": "u"}), llmEv(),
      aTool("gmail_read", %*{"id": "g"}), llmEv()]
    # Two clean supporters (runA/runC; runB generates the
    # candidate but its interior tool disqualifies it) out of five: a
    # minority.
    assert majorityCount(@[runA, runB, runC, gmailRun, fetchRun]) == 0
    # Two of four is exactly half: not a majority either.
    assert majorityCount(@[runA, runB, runC, gmailRun]) == 0
    # Three of five (runB disqualified by the A1 rule): kept.
    assert majorityCount(@[runA, runB, runC, searchRun, gmailRun]) == 3

  test "alignment: a unanimous message source templates from message, not previous out":
    let runA = @[llmEv(), aTool("search_web", %*{"query": "cats-42"}),
      llmEv(), aTool("fetch_url", %*{"url": "u"}), llmEv()]
    let runC = @[llmEv(), aTool("search_web", %*{"query": "cats-42"}),
      llmEv(), aTool("fetch_url", %*{"url": "v"}), llmEv()]
    # A disqualified interior-tool execution keeps the pairwise LCS
    # candidate alive without supporting or voting on provenance.
    let detour = @[llmEv(),
      aTool("gmail_search", %*{"query": "g"}),
      aTool("search_web", %*{"query": "cats-42"}),
      aTool("fetch_url", %*{"url": "w"}), llmEv()]
    let execs = @[recOfS12("cats-42", runA),
      recOfS12("cats-42", runC),
      recOfS12("unrelated words", detour)]
    var found: ConsensusCluster
    var have = false
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>tool:fetch_url>llm":
        found = c
        have = true
    assert have
    assert found.count == 2
    assert found.steps[1].provArgs.len == 1
    assert found.steps[1].provArgs[0].src == psMessage
    assert found.steps[1].provArgs[0].step == -1
    let (ok, manifest, problems) = consensusToManifest(found)
    assert ok, problems.join(" | ")
    let nodes = manifest.jget("nodes")
    assert nodes.len == 4
    assert nodes[1].jget("args")["query"].getStr() == "{{message}}"
    assert "message" in nodes[1].jget("inKeys").mapIt(it.getStr())

  test "alignment: a unanimous bound-donor source templates from that donor outKey":
    let runA = @[llmEv(),
      aToolOut("search_web", %*{"query": "dogs"}, "cats-42"),
      llmEv(), aTool("gmail_read", %*{"id": "cats-42"}), llmEv()]
    let runC = @[llmEv(),
      aToolOut("search_web", %*{"query": "dogs"}, "cats-42"),
      llmEv(), aTool("gmail_read", %*{"id": "cats-42"}), llmEv()]
    # A trailing-tool execution generates the tool-ending candidate
    # via pairwise LCS and never supports (a trailing tool after the
    # bound gmail_read disqualifies it).
    let detour = @[llmEv(),
      aToolOut("search_web", %*{"query": "dogs"}, "cats-42"),
      llmEv(), aTool("gmail_read", %*{"id": "cats-42"}),
      aTool("gmail_search", %*{"query": "g"})]
    let execs = @[recOfS12("", runA), recOfS12("", runC),
      recOfS12("", detour)]
    var found: ConsensusCluster
    var have = false
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>llm>tool:gmail_read":
        found = c
        have = true
    assert have
    assert found.count == 2
    assert found.steps[3].provArgs.len == 1
    assert found.steps[3].provArgs[0].src == psStepOutput
    assert found.steps[3].provArgs[0].step == 1
    assert found.steps[3].provArgs[0].exact
    let (ok, manifest, problems) = consensusToManifest(found)
    assert ok, problems.join(" | ")
    let nodes = manifest.jget("nodes")
    assert nodes.len == 4
    let read = nodes[3]
    assert read.jget("tool").getStr() == "gmail_read"
    assert read.jget("args")["id"].getStr() == "{{out2}}"
    assert "out2" in read.jget("inKeys").mapIt(it.getStr())

  test "alignment: a prefix-tool donor no longer supports":
    # Under prefix coverage every tool step in a supporting execution
    # is bound, so a psStepOutput donor sitting in a prefix tool can
    # never support: no aligned candidate cluster is emitted.
    let runA = @[aToolOut("fetch_url", %*{"url": "u"}, "cats-42"),
      llmEv(), aTool("search_web", %*{"query": "cats-42"}), llmEv()]
    let runC = @[aToolOut("gmail_search", %*{"query": "g"}, "cats-42"),
      llmEv(), aTool("search_web", %*{"query": "cats-42"}), llmEv()]
    let execs = @[recOfS12("", runA), recOfS12("", runC)]
    var have = false
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>llm":
        have = true
    assert not have

  test "alignment: a prefix-tool prior-arg donor no longer supports":
    # The copied value comes from a prefix tool's args, before the
    # first bound llm. Prefix coverage disqualifies such executions,
    # so no aligned candidate cluster is emitted.
    let runA = @[aTool("fetch_url", %*{"url": "cats-42"}), llmEv(),
      aTool("search_web", %*{"query": "cats-42"}), llmEv()]
    let runC = @[aTool("gmail_search", %*{"query": "cats-42"}), llmEv(),
      aTool("search_web", %*{"query": "cats-42"}), llmEv()]
    let execs = @[recOfS12("", runA), recOfS12("", runC)]
    var have = false
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>llm":
        have = true
    assert not have

  test "alignment: a unanimous bound prior-arg source refuses emission by name":
    # Mirror of the exact-path prior-arg refusal pin: the donor step is
    # bound in the aligned candidate (search_web at candidate index 1),
    # so psStepArg survives remapped to step 1 and consensusToManifest
    # refuses the arg by name instead of templating it.
    let runA = @[llmEv(), aTool("search_web", %*{"query": "cats-42"}),
      aTool("gmail_read", %*{"id": "cats-42"}), llmEv()]
    let runC = @[llmEv(), aTool("search_web", %*{"query": "cats-42"}),
      llmEv(), aTool("gmail_read", %*{"id": "cats-42"})]
    let execs = @[recOfS12("", runA), recOfS12("", runC)]
    var found: ConsensusCluster
    var have = false
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web>tool:gmail_read":
        found = c
        have = true
    assert have
    assert found.count == 2
    assert found.steps[2].provArgs.len == 1
    assert found.steps[2].provArgs[0].src == psStepArg
    assert found.steps[2].provArgs[0].step == 1
    assert found.steps[2].provArgs[0].exact
    let (ok, _, problems) = consensusToManifest(found)
    assert not ok
    let msg = problems.join(" | ")
    assert msg.contains("no manifest node carries"), msg
    assert msg.contains("step 3 arg 'id'"), msg

  test "alignment: occurrences differing only in translated provenance are ambiguous":
    let message = "please find cats-42 now"
    let ambiguous = @[llmEv(),
      aTool("search_web", %*{"query": "cats-42"}),
      aTool("search_web", %*{"query": "cats-42"})]
    # Clean supporters stay prefix-clean: an llm trailing the
    # tool-ending candidate is tolerated, while the ambiguous run's
    # repeated search trails the bound candidate and disqualifies.
    let cleanA = @[llmEv(),
      aTool("search_web", %*{"query": "cats-42"}), llmEv()]
    let cleanB = @[llmEv(),
      aTool("search_web", %*{"query": "cats-42"}), llmEv()]
    let ambRec = recOfS12(message, ambiguous)
    assert ambRec.steps.len == 3
    assert ambRec.steps[1].argKeys == ambRec.steps[2].argKeys
    assert ambRec.steps[1].litArgs.len == 1
    assert ambRec.steps[2].litArgs.len == 1
    assert ambRec.steps[1].litArgs[0].key ==
      ambRec.steps[2].litArgs[0].key
    assert ambRec.steps[1].litArgs[0].value.getStr() ==
      ambRec.steps[2].litArgs[0].value.getStr()
    assert ambRec.steps[1].provArgs.len == 1
    assert ambRec.steps[2].provArgs.len == 1
    assert ambRec.steps[1].provArgs[0].key ==
      ambRec.steps[2].provArgs[0].key
    assert ambRec.steps[1].provArgs[0].src == psMessage
    assert ambRec.steps[2].provArgs[0].src == psStepArg
    assert ambRec.steps[1].provArgs[0].step == -1
    assert ambRec.steps[2].provArgs[0].step == 1
    let execs = @[ambRec, recOfS12(message, cleanA),
      recOfS12(message, cleanB)]
    var found: ConsensusCluster
    var have = false
    for c in alignedClusters(execs):
      if c.signature == "llm>tool:search_web":
        found = c
        have = true
    assert have
    assert found.count == 2
    assert found.steps[1].provArgs.len == 1
    assert found.steps[1].provArgs[0].src == psMessage

suite "skill distillation router induction (S13b)":

  proc rTool(name: string, args: JsonNode): JsonNode =
    %*{"type": "tool", "tool": name, "ok": true, "args": args}

  proc rRec(events: seq[JsonNode], msg: string): ExecutionRecord =
    let (ok, r) = executionRecord("greeter", events, replied = true)
    assert ok
    result = r
    result.message = msg

  let catsRun = @[llmEv(), rTool("search_web", %*{"query": "x"}), llmEv()]
  let dogsRun = @[llmEv(), rTool("fetch_url", %*{"url": "u"}), llmEv()]
  let catMsgs = @["cats are fluffy", "tell me about cats"]
  let dogMsgs = @["dogs bark loudly", "my dog barks"]

  proc branchExecs(): seq[ExecutionRecord] =
    @[rRec(catsRun, catMsgs[0]), rRec(catsRun, catMsgs[1]),
      rRec(dogsRun, dogMsgs[0]), rRec(dogsRun, dogMsgs[1])]

  test "two branches induce a router manifest with token guards":
    let execs = branchExecs()
    let clusters = consensusClusters(execs)
    assert clusters.len == 2
    let (ok, manifest, problems) = routerManifestFor(clusters, execs,
      prompts = @["Plan.", "Answer."])
    assert ok, $problems
    discard validateSkillGraph(manifest)
    let nodes = manifest.jget("nodes")
    assert nodes[0].jget("name").getStr() == "route"
    assert nodes[0].jget("kind").getStr() == "router"
    let routes = nodes[0].jget("routes")
    assert routes.len == 2
    # Vote tie -> signature ascending: fetch_url branch is b1.
    assert routes[0].jget("label").getStr() == "b1"
    assert routes[0].jget("dst").getStr() == "b1_llm1"
    assert routes[0].jget("when") ==
      %*{"key": "message", "op": "contains", "value": "bark"}
    assert routes[1].jget("label").getStr() == "b2"
    assert routes[1].jget("dst").getStr() == "b2_llm1"
    assert routes[1].jget("when").jget("value").getStr() == "cats"
    # Branch chains: renamed nodes/keys, next wired, END at branch ends.
    assert nodes[1].jget("name").getStr() == "b1_llm1"
    assert nodes[1].jget("next").getStr() == "b1_tool_fetch_url_2"
    assert nodes[1].jget("outKey").getStr() == "b1out1"
    assert nodes[2].jget("inKeys") == %*["b1out1"]
    # S17: both branches carried one identical closed-shape constant
    # per execution pair ("u" / "x"), so those args now literalize
    # and must flow through the branch renames unchanged, while
    # inKeys still declare the renamed source key.
    assert nodes[2].jget("args") == %*{"url": "u"}
    assert nodes[5].jget("args") == %*{"query": "x"}
    assert nodes[3].jget("next").getStr() == "END"
    assert nodes[3].jget("outKey").getStr() == "reply"
    assert "{{b1out2}}" in nodes[3].jget("prompt").getStr()
    assert nodes[4].jget("name").getStr() == "b2_llm1"
    assert nodes[4].jget("next").getStr() == "b2_tool_search_web_2"
    assert nodes[6].jget("next").getStr() == "END"

  test "longer-token branch is declared before a shorter-token higher-vote one":
    let catToolRun = catsRun
    let catsToolRun = dogsRun
    var execs: seq[ExecutionRecord] = @[]
    for msg in ["my cat naps", "a cat runs", "the cat sits"]:
      execs.add(rRec(catToolRun, msg))
    for msg in ["cats are fluffy", "tell me about cats"]:
      execs.add(rRec(catsToolRun, msg))
    let clusters = consensusClusters(execs)
    assert clusters.len == 2
    # Vote order: search_web/cat (3) then fetch_url/cats (2).
    let (ok, manifest, problems) = routerManifestFor(clusters, execs,
      prompts = @["Plan.", "Answer."])
    assert ok, $problems
    discard validateSkillGraph(manifest)
    let nodes = manifest.jget("nodes")
    let routes = nodes[0].jget("routes")
    assert routes.len == 2
    # S2: longer token "cats" (4) precedes "cat" (3) despite fewer votes.
    assert routes[0].jget("when").jget("value").getStr() == "cats"
    assert routes[0].jget("label").getStr() == "b1"
    assert routes[0].jget("dst").getStr() == "b1_llm1"
    assert routes[1].jget("when").jget("value").getStr() == "cat"
    assert routes[1].jget("label").getStr() == "b2"
    assert routes[1].jget("dst").getStr() == "b2_llm1"
    assert nodes[1].jget("name").getStr() == "b1_llm1"
    assert nodes[2].jget("name").getStr() == "b1_tool_fetch_url_2"
    assert nodes[4].jget("name").getStr() == "b2_llm1"
    assert nodes[5].jget("name").getStr() == "b2_tool_search_web_2"

  test "equal-length tokens keep vote order":
    let zebraRun = catsRun
    let alphaRun = dogsRun
    var execs: seq[ExecutionRecord] = @[]
    for msg in ["zebra runs", "a zebra jumps", "zebra here"]:
      execs.add(rRec(zebraRun, msg))
    for msg in ["alpha walks", "alpha slowly"]:
      execs.add(rRec(alphaRun, msg))
    let clusters = consensusClusters(execs)
    assert clusters.len == 2
    let (ok, manifest, problems) = routerManifestFor(clusters, execs,
      prompts = @["Plan.", "Answer."])
    assert ok, $problems
    discard validateSkillGraph(manifest)
    let routes = manifest.jget("nodes")[0].jget("routes")
    assert routes.len == 2
    # Both tokens are 5 chars: the higher-vote branch stays first even
    # though "zebra" sorts after "alpha".
    assert routes[0].jget("when").jget("value").getStr() == "zebra"
    assert routes[0].jget("label").getStr() == "b1"
    assert routes[1].jget("when").jget("value").getStr() == "alpha"
    assert routes[1].jget("label").getStr() == "b2"

  test "tokenless branch stays after all token branches":
    let plainRun = catsRun
    let gammaRun = dogsRun
    var execs: seq[ExecutionRecord] = @[]
    for msg in ["alpha beta", "beta alpha", "alpha beta"]:
      execs.add(rRec(plainRun, msg))
    for msg in ["gamma alpha", "gamma beta"]:
      execs.add(rRec(gammaRun, msg))
    let clusters = consensusClusters(execs)
    assert clusters.len == 2
    let (ok, manifest, problems) = routerManifestFor(clusters, execs,
      prompts = @["Plan.", "Answer."])
    assert ok, $problems
    discard validateSkillGraph(manifest)
    let routes = manifest.jget("nodes")[0].jget("routes")
    assert routes.len == 2
    # The higher-vote branch shares every word and has no token; the
    # lower-vote branch's "gamma" guard is declared first.
    assert routes[0].jget("when").jget("value").getStr() == "gamma"
    assert routes[0].jget("label").getStr() == "b1"
    assert routes[0].jget("dst").getStr() == "b1_llm1"
    assert not routes[1].hasKey("when")
    assert routes[1].jget("label").getStr() == "b2"
    assert routes[1].jget("dst").getStr() == "b2_llm1"

  test "two tokenless branches keep only the first and drop the rest":
    # S2: no-when routes are unconditional returns at their declaration
    # position, so only the first tokenless branch (vote order) can be
    # emitted; later tokenless branches are shadowed and dropped.
    let plainRun = @[llmEv()]
    let sharedMsgs = ["shared words", "shared words"]
    let tokenMsgs = ["zebra shared words", "zebra shared words"]
    var execs: seq[ExecutionRecord] = @[]
    for msg in sharedMsgs:
      execs.add(rRec(plainRun, msg))
    for msg in sharedMsgs:
      execs.add(rRec(dogsRun, msg))
    for msg in tokenMsgs:
      execs.add(rRec(catsRun, msg))
    let clusters = consensusClusters(execs)
    assert clusters.len == 3
    # Vote order: llm-only, fetch_url, search_web.
    assert clusters[0].signature == "llm"
    assert clusters[1].signature == "llm>tool:fetch_url>llm"
    assert clusters[2].signature == "llm>tool:search_web>llm"
    let (ok, manifest, problems) = routerManifestFor(clusters, execs)
    assert ok, $problems
    discard validateSkillGraph(manifest)
    let routes = manifest.jget("nodes")[0].jget("routes")
    assert routes.len == 2
    assert routes[0].jget("label").getStr() == "b1"
    assert routes[0].jget("when").jget("value").getStr() == "zebra"
    assert routes[1].jget("label").getStr() == "b2"
    assert not routes[1].hasKey("when")
    assert routes[1].jget("dst").getStr() == "b2_llm1"
    var names: seq[string] = @[]
    for n in manifest.jget("nodes"):
      names.add(n.jget("name").getStr())
    assert "b1_tool_search_web_2" in names
    assert "b2_llm1" in names
    for name in names:
      assert not name.startsWith("b3"), $names
    assert "fetch_url" notin $manifest

  test "two tokenless branches alone refuse induction after dropping one":
    let execs = @[
      rRec(@[llmEv()], "same words here"), rRec(@[llmEv()], "same words here"),
      rRec(catsRun, "same words here"), rRec(catsRun, "same words here")]
    let clusters = consensusClusters(execs)
    assert clusters.len == 2
    let (ok, _, problems) = routerManifestFor(clusters, execs)
    assert not ok
    assert problems.len > 0
    assert "at least 2" in problems[0]

  test "router induction needs at least two branches":
    let execs = @[rRec(catsRun, catMsgs[0]), rRec(catsRun, catMsgs[1])]
    let (ok, _, problems) = routerManifestFor(consensusClusters(execs), execs)
    assert not ok
    assert "at least 2" in problems[0]

  test "every translatable branch becomes a route":
    let tools = ["search_web", "fetch_url", "gmail_search", "gmail_read"]
    let words = ["alpha", "bravo", "charlie", "delta", "echo"]
    var execs: seq[ExecutionRecord] = @[]
    for wi, w in words:
      let run = if wi == 0: @[llmEv()]
        else: @[llmEv(), rTool(tools[wi - 1], %*{"query": "x"}), llmEv()]
      execs.add(rRec(run, "please " & w & " now"))
      execs.add(rRec(run, w & " again please"))
    let clusters = consensusClusters(execs)
    assert clusters.len == 5
    let (ok, manifest, problems) = routerManifestFor(clusters, execs)
    assert ok, $problems
    let routes = manifest.jget("nodes")[0].jget("routes")
    assert routes.len == 5
    assert routes.mapIt(it.jget("label").getStr()) ==
      @["b1", "b2", "b3", "b4", "b5"]
    var seen: seq[string] = @[]
    for route in routes:
      seen.add(route.jget("when").jget("value").getStr())
    for w in words:
      assert w in seen
    assert seen.len == 5
    discard validateSkillGraph(manifest)

  test "fifth-by-votes branch with longest token is declared first":
    let tools = ["search_web", "fetch_url", "gmail_search", "gmail_read"]
    let words = ["cat", "bear", "zebra", "monkey", "elephant"]
    let votes = [6, 5, 4, 3, 2]
    var execs: seq[ExecutionRecord] = @[]
    for wi, w in words:
      let run = if wi == 0: @[llmEv()]
        else: @[llmEv(), rTool(tools[wi - 1], %*{"query": "x"}), llmEv()]
      for vi in 0 ..< votes[wi]:
        let msg = if vi mod 2 == 0: "please " & w & " now"
          else: w & " again please"
        execs.add(rRec(run, msg))
    let clusters = consensusClusters(execs)
    assert clusters.len == 5
    assert clusters[4].count == 2
    let (ok, manifest, problems) = routerManifestFor(clusters, execs)
    assert ok, $problems
    let routes = manifest.jget("nodes")[0].jget("routes")
    assert routes.len == 5
    # Longest token ("elephant", 8 chars) wins despite the fifth vote rank.
    assert routes[0].jget("when").jget("value").getStr() == "elephant"
    assert routes[0].jget("label").getStr() == "b1"
    assert routes[0].jget("dst").getStr() == "b1_llm1"
    discard validateSkillGraph(manifest)

  proc rTurn(msg: string, mid: seq[JsonNode]): seq[JsonNode] =
    result = @[%*{"type": "turn_start", "turn_id": "t",
      "user_message": msg, "skills": ["greeter@abc123"]}]
    result.add(mid)
    result.add(%*{"type": "turn_end", "reply": "done"})

  test "distilledManifestFor induces the router from stamped turns":
    var events: seq[JsonNode] = @[]
    for m in catMsgs:
      events.add(rTurn(m, catsRun))
    for m in dogMsgs:
      events.add(rTurn(m, dogsRun))
    let (ok, manifest, problems) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert ok, $problems
    assert manifest.jget("nodes")[0].jget("kind").getStr() == "router"
    discard validateSkillGraph(manifest)

  test "one translatable cluster plus a loop-only one stays single-branch":
    let loopRun = @[llmEv(), toolEv("run_graph"), llmEv()]
    var events: seq[JsonNode] = @[]
    for m in catMsgs:
      events.add(rTurn(m, catsRun))
    for m in dogMsgs:
      events.add(rTurn(m, loopRun))
    let (ok, manifest, problems) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert ok, $problems
    assert manifest.jget("nodes")[0].jget("kind").getStr() != "router"
    assert manifest.jget("nodes").len == 3

suite "skill distillation constant-arg literals (S17)":

  proc cTool(name: string, args: JsonNode): JsonNode =
    %*{"type": "tool", "tool": name, "ok": true, "args": args}

  proc cCluster(skill: string, runs: seq[seq[JsonNode]]): ConsensusCluster =
    var execs: seq[ExecutionRecord] = @[]
    for events in runs:
      let (ok, r) = executionRecord(skill, events, replied = true)
      assert ok
      execs.add(r)
    let clusters = consensusClusters(execs)
    assert clusters.len == 1
    clusters[0]

  proc cRun(section: string): seq[JsonNode] =
    @[llmEv(), cTool("self_inventory", %*{"section": section}), llmEv()]

  test "recorded stage-B shape: identical section=all literalizes":
    let c = cCluster("self-knowledge", @[cRun("all"), cRun("all")])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("tool").getStr() == "self_inventory"
    assert nodes[1].jget("args") == %*{"section": "all"}
    assert nodes[1].jget("inKeys") == %*["out1"]
    assert skillGraphProblems(manifest).len == 0
    discard validateSkillGraph(manifest)

  test "varying closed-shape values template and never appear":
    let c = cCluster("self-knowledge", @[cRun("all"), cRun("skills")])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    assert manifest.jget("nodes")[1].jget("args") ==
      %*{"section": "{{out1}}"}
    assert "\"all\"" notin $manifest
    assert "\"skills\"" notin $manifest
    discard validateSkillGraph(manifest)

  test "an identical string over 32 chars templates, value absent":
    let longVal = "all-sections-of-the-complete-inventory"
    assert longVal.len > 32
    let c = cCluster("self-knowledge", @[cRun(longVal), cRun(longVal)])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    assert manifest.jget("nodes")[1].jget("args") ==
      %*{"section": "{{out1}}"}
    assert longVal notin $manifest
    discard validateSkillGraph(manifest)

  test "exactly 32 closed-shape chars still literalize":
    let v = "a".repeat(32)
    let c = cCluster("self-knowledge", @[cRun(v), cRun(v)])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    assert manifest.jget("nodes")[1].jget("args") == %*{"section": v}
    discard validateSkillGraph(manifest)

  test "an identical spacey string templates, value absent":
    let c = cCluster("self-knowledge",
      @[cRun("all sections please"), cRun("all sections please")])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    assert manifest.jget("nodes")[1].jget("args") ==
      %*{"section": "{{out1}}"}
    assert "all sections please" notin $manifest
    discard validateSkillGraph(manifest)

  test "identical empty string templates (length 1..32 closed shape)":
    let c = cCluster("self-knowledge", @[cRun(""), cRun("")])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    assert manifest.jget("nodes")[1].jget("args") ==
      %*{"section": "{{out1}}"}
    discard validateSkillGraph(manifest)

  test "identical number and bool scalars literalize with type intact":
    let runA = @[llmEv(), cTool("search_web", %*{"count": 3,
      "dry_run": true, "ratio": 2.5, "verbose": false,
      "query": "alpha"}), llmEv()]
    let runB = @[llmEv(), cTool("search_web", %*{"count": 3,
      "dry_run": true, "ratio": 2.5, "verbose": false,
      "query": "beta"}), llmEv()]
    let c = cCluster("lookup-skill", @[runA, runB])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let args = manifest.jget("nodes")[1].jget("args")
    assert args.jget("count").kind == JInt
    assert args.jget("count").getInt() == 3
    assert args.jget("dry_run").kind == JBool
    assert args.jget("dry_run").getBool()
    assert args.jget("verbose").kind == JBool
    assert not args.jget("verbose").getBool()
    assert args.jget("ratio").kind == JFloat
    assert args.jget("ratio").getFloat() == 2.5
    # The varying string alongside still templates.
    assert args.jget("query") == %"{{out1}}"
    discard validateSkillGraph(manifest)

  test "first-step tool with a constant arg literalizes, inKeys message":
    let run = @[cTool("search_web", %*{"query": "cats"}), llmEv()]
    let c = cCluster("lookup-skill", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes[0].jget("args") == %*{"query": "cats"}
    assert nodes[0].jget("inKeys") == %*["message"]
    assert skillGraphProblems(manifest).len == 0
    discard validateSkillGraph(manifest)

  test "identical nested object/array args never literalize":
    let args = %*{"filter": {"section": "all"}, "ids": [1, 2]}
    let run = @[llmEv(), cTool("search_web", args), llmEv()]
    let c = cCluster("lookup-skill", @[run, run])
    let (ok, manifest, problems) = consensusToManifest(c)
    assert ok, $problems
    assert manifest.jget("nodes")[1].jget("args") ==
      %*{"filter": "{{out1}}", "ids": "{{out1}}"}
    assert "\"all\"" notin $manifest
    discard validateSkillGraph(manifest)

  test "signatures are unchanged by literal capture":
    let withAll = executionSteps(@[llmEv(),
      cTool("self_inventory", %*{"section": "all"}), llmEv()])
    let withOther = executionSteps(@[llmEv(),
      cTool("self_inventory", %*{"section": "some-other-value"}), llmEv()])
    assert signatureOf(withAll) == "llm>tool:self_inventory>llm"
    assert signatureOf(withAll) == signatureOf(withOther)
    assert "section" notin signatureOf(withAll)
    let varying = cCluster("self-knowledge", @[cRun("all"), cRun("skills")])
    let constant = cCluster("self-knowledge", @[cRun("all"), cRun("all")])
    assert varying.signature == constant.signature
    assert varying.signature == "llm>tool:self_inventory>llm"

  proc cTurn(stamp: string, mid: seq[JsonNode]): seq[JsonNode] =
    result = @[%*{"type": "turn_start", "turn_id": "t",
      "user_message": "hi", "skills": [stamp]}]
    result.add(mid)
    result.add(%*{"type": "turn_end", "reply": "done"})

  test "aligned fallback literalizes an identical constant at embeddings":
    # Same greedy-embedding intersection as exact consensus: the
    # aligned candidate's search_web query is "all" in every
    # supporting execution, so it literalizes; varying queries
    # stay templated (pinned by the S12 suite above). The prefix-
    # clean supporters vary by llm placement around the bound tools /
    # trailing llm, and runB's interior tool generates the candidate
    # while disqualifying itself.
    let runA = @[llmEv(), cTool("search_web", %*{"query": "all"}),
      llmEv(), cTool("fetch_url", %*{"url": "u"})]
    let runB = @[llmEv(), cTool("fetch_url", %*{"url": "w"}), llmEv(),
      cTool("search_web", %*{"query": "all"}),
      cTool("fetch_url", %*{"url": "x"})]
    let runC = @[llmEv(),
      cTool("search_web", %*{"query": "all", "id": "i"}),
      cTool("fetch_url", %*{"url": "v"}), llmEv()]
    var events: seq[JsonNode] = @[]
    for run in @[runA, runB, runC]:
      events.add(cTurn("greeter@abc123", run))
    let (ok, manifest, problems) = distilledManifestFor(events,
      stampName = "greeter", manifestName = "greeter", bodyHash = "abc123")
    assert ok, $problems
    let nodes = manifest.jget("nodes")
    assert nodes.len == 3
    assert nodes[1].jget("tool").getStr() == "search_web"
    assert nodes[1].jget("args") == %*{"query": "all"}
    assert nodes[1].jget("inKeys") == %*["out1"]
    discard validateSkillGraph(manifest)
