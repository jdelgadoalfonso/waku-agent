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
