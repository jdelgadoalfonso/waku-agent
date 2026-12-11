## Graph registry pins for the agent-aware topologies: the triage
## picture the dashboard draws must include `delegate_agent` exactly
## when agents are enabled, and stay byte-identical when none are.
## Pure and offline: no plugins loaded, no network.

import std/json
import std/unittest

import ../src/graph/registry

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

suite "graph registry agent-aware topologies":

  test "builtins without agents keep the plain triage topology":
    let wfs = builtinWorkflows()
    assert wfs.len == 2
    assert wfs[0]["name"].getStr() == "triage"
    assert wfs[0]["nodes"].len == 5
    assert not hasNode(wfs[0], "delegate_agent")
    assert not hasEdge(wfs[0], "gather", "delegate_agent")

  test "builtins with agents draw delegate_agent on triage only":
    let wfs = builtinWorkflows(@["brief", "gather"])
    assert wfs.len == 2
    assert hasNode(wfs[0], "delegate_agent")
    assert hasEdge(wfs[0], "gather", "delegate_agent")
    assert wfs[1]["name"].getStr() == "gather"
    assert not hasNode(wfs[1], "delegate_agent")

  test "enabled workflows carry the agent routes, or none by default":
    let withAgents = enabledWorkflows(@["triage", "gather"],
      @["brief"])
    assert withAgents.len == 2
    assert hasNode(withAgents[0], "delegate_agent")
    assert hasEdge(withAgents[0], "gather", "delegate_agent")
    let plain = enabledWorkflows(@["triage"])
    assert plain.len == 1
    assert not hasNode(plain[0], "delegate_agent")
