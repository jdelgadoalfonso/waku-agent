## The gate prompt cites each roster agent's card, and the triage
## topology gains its delegate node exactly when agent routes exist.
## Pure and offline. (The per-turn task filter that used to narrow the
## offer here is gone: triage always offers the whole runnable roster.)

import std/json
import std/strutils
import std/unittest

import ../src/graph/agents
import ../src/loop
import ../src/triage

suite "triage prompt roster":
  test "the gate prompt cites name plus when_to_use (S4)":
    enrollAgent(%*{"name": "wtuagent", "kind": "graph",
      "when_to_use": "summarize the week", "tasks": ["research"]})
    let prompt = triagePromptFor(@["quick", "full", "wtuagent"])
    assert "wtuagent — summarize the week" in prompt

suite "triage topology with agent routes":
  proc hasNode(wf: JsonNode, name: string): bool =
    for n in wf["nodes"]:
      if n["name"].getStr() == name:
        return true
    false

  proc hasEdge(wf: JsonNode, src, dst: string): bool =
    for e in wf["edges"]:
      if e["src"].getStr() == src and e["dst"].getStr() == dst and
          e["conditional"].getBool():
        return true
    false

  test "no agent routes keeps the plain five-node topology":
    let d = triageTopology()
    assert d["nodes"].len == 5
    assert not hasNode(d, "delegate_agent")
    assert not hasEdge(d, "gather", "delegate_agent")
    assert not hasNode(d, "decision_gate"),
      "the described (unwired) topology carries no decision gate"

  test "agent routes add the delegate node and router edge":
    let d = triageTopology(@["brief", "gather"])
    assert hasNode(d, "delegate_agent")
    assert hasEdge(d, "gather", "delegate_agent")

  test "gate names and duplicates never fork a second delegate node":
    # The live binder drops quick/full and dedupes through
    # `agentRoutesIn`; the topology must apply the same rule, or its
    # router would carry a quick label onto the delegate node too.
    let d = triageTopology(@["quick", "full", "brief", "brief", ""])
    var delegates = 0
    for n in d["nodes"]:
      if n["name"].getStr() == "delegate_agent":
        inc delegates
    assert delegates == 1
    assert hasEdge(d, "gather", "delegate_agent")
