## `run_graph` tool pins: launching a named graph from chat is
## validated before anything runs — an unwired runner refuses
## honestly, `triage` and unknown names never reach the runner, and
## tool/fetch-capable plugins stay behind the experimental flag.
## Offline: both seams are stubs recording every call.

import std/[json, strutils, unittest]

import ../src/rungraph
import ../src/tools

type CallLog = ref object
  ## A closure cannot capture a local `seq`, so the stub runner
  ## records into this ref (the supervisor suite's pattern).
  calls: seq[string]

proc stubRun(log: CallLog): GraphRunFn =
  ## A runner that records "name|message" and answers canned text.
  result = proc(name, message: string): string {.closure.} =
    log.calls.add(name & "|" & message)
    "ran " & name & " with: " & message

proc stubRunnable(): RunnableFn =
  result = proc(): seq[RunnableGraph] {.closure.} =
    @[(name: "gather", needsTools: false),
      (name: "plugin:textops", needsTools: false),
      (name: "plugin:powerful", needsTools: true)]

suite "run_graph":
  test "without a runner it refuses honestly and runs nothing":
    let tool = makeRunGraphTool()
    check tool.fn(%*{"name": "gather"}).contains(
      "not available in this context")

  test "unknown names and triage never reach the runner":
    let log = CallLog(calls: @[])
    let tool = makeRunGraphTool(stubRunnable(), stubRun(log))
    check tool.fn(%*{"name": "nope"}).contains("Unknown graph 'nope'")
    check tool.fn(%*{"name": "triage"}).contains("router, not a launchable")
    check tool.fn(%*{"name": ""}).contains("No graph name given")
    check log.calls.len == 0

  test "gather and bare plugin names forward to the runner":
    let log = CallLog(calls: @[])
    let tool = makeRunGraphTool(stubRunnable(), stubRun(log))
    check tool.fn(%*{"name": "gather", "message": "the morning brief"}) ==
      "ran gather with: the morning brief"
    check tool.fn(%*{"name": "textops", "message": "fix this text"}) ==
      "ran plugin:textops with: fix this text"
    check log.calls == @["gather|the morning brief",
      "plugin:textops|fix this text"]

  test "tool/fetch plugins require the experimental flag":
    let log = CallLog(calls: @[])
    let off = makeRunGraphTool(stubRunnable(), stubRun(log))
    let refused = off.fn(%*{"name": "plugin:powerful", "message": "go"})
    check refused.contains("WAKU_EXPERIMENTAL")
    check log.calls.len == 0
    let on = makeRunGraphTool(stubRunnable(), stubRun(log),
      experimental = true)
    check on.fn(%*{"name": "plugin:powerful", "message": "go"}) ==
      "ran plugin:powerful with: go"
    check log.calls == @["plugin:powerful|go"]

  test "the registry shape requires a name":
    let tool = makeRunGraphTool()
    check tool.name == "run_graph"
    check tool.inputSchema["required"].len == 1
    check tool.inputSchema["required"][0].getStr() == "name"
