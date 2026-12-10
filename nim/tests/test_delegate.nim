## Slice 1 RED/GREEN: pure productive-caller helpers stay offline.
## No spawn, no tracer IO, no clock — injected child lines only.

import std/json
import std/strutils
import std/unittest

import ../src/aggregate
import ../src/delegate
import ../src/delegation
import ../src/supervisor
import ../src/tools
import ../src/triage

suite "delegate slice 1":

  test "argv is same binary with worker role and agent":
    assert delegateArgv("waku", "gather") ==
      @["waku", "--role", "worker", "--agent", "gather"]

  test "task line round-trips through parseTaskLine":
    let line = delegateTaskLine("t_1", "t_2", "gather news", "", 30000, 8)
    var err = ""
    assert parseTaskLine(line, err)
    assert line["trace_id"].getStr() == "t_1"
    assert line["budget"]["timeout_ms"].getInt() == 30000

  test "timeout seconds never kill before the child votes":
    assert delegateTimeoutSec(30000) == 31
    assert delegateTimeoutSec(30001) == 32
    assert delegateTimeoutSec(0) == 1
    assert delegateTimeoutSec(1000) == 2

  test "the brief loop worker gets a turn budget, not a graph budget":
    # Live 2026-12-10: the uniform 30s budget killed the brief loop
    # worker mid-turn (it runs a full loop turn, not a bounded graph
    # run), so the delegation failed open with no child lines.
    assert delegateTimeoutMsFor("brief", delegateDefaultTimeoutMs) ==
      delegateBriefTimeoutMs
    assert delegateTimeoutMsFor("brief", delegateDefaultTimeoutMs) >= 180_000
    assert delegateTimeoutMsFor("gather", delegateDefaultTimeoutMs) ==
      delegateDefaultTimeoutMs
    assert delegateTimeoutMsFor("plugin:textops",
      delegateDefaultTimeoutMs) == delegateDefaultTimeoutMs
    assert delegateTimeoutMsFor("brief", 5000) == 5000

  test "reply is the last done payload":
    let lines = @[
      makeChildLine("event", "t_1", "t_2", "gather", 0,
        %*{"kind": "node_end"}),
      makeChildLine("done", "t_1", "t_2", "gather", 4321,
        %*{"reply": "first"}),
      makeChildLine("done", "t_1", "t_2", "gather", 4321,
        %*{"reply": "second"}),
    ]
    assert delegateReply(lines) == "second"
    let res = delegateLoopResult(lines)
    assert res.reply == "second"
    assert res.iterations == 1
    assert res.toolCalls.len == 0

  test "error-only turn answers empty for fail-open":
    let lines = @[makeChildLine("error", "t_1", "t_2", "gather", 0,
      %*{"message": "boom"})]
    assert delegateReply(lines) == ""
    assert delegateLoopResult(lines).reply == ""

  test "trace pairs keep order and stamp identity":
    let lines = @[makeChildLine("done", "t_1", "t_2", "gather", 4321,
      %*{"reply": "ok"})]
    let pairs = delegateTracePairs(lines)
    assert pairs.len == 1
    assert pairs[0].kind == "worker_done"
    assert pairs[0].ev["agent"].getStr() == "gather"
    assert pairs[0].ev["pid"].getInt() == 4321
    assert pairs[0].ev["trace_id"].getStr() == "t_1"

  test "slice 10: a cost child rides the trace pairs before done":
    let lines = @[
      makeChildLine("cost", "t_1", "t_2", "gather", 0,
        %*{"kind": "gather", "model": "m", "in": 7, "out": 3}),
      makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{"reply": "ok"}),
    ]
    let pairs = delegateTracePairs(lines)
    assert pairs.len == 2
    assert pairs[0].kind == "cost"
    assert pairs[0].ev["agent"].getStr() == "gather"
    assert pairs[0].ev["trace_id"].getStr() == "t_1"
    assert pairs[0].ev["turn_id"].getStr() == "t_2"
    assert pairs[1].kind == "worker_done"

  test "edge is shaped like the engine route event":
    let ev = delegateEdge("orchestrator", "gather", "t_1", "t_2",
      "gather", "nightly")
    assert ev["workflow"].getStr() == "gather"
    assert ev["router"].getStr() == "orchestrator"
    assert ev["target"].getStr() == "gather"

suite "delegate slice 2a":

  test "done answers through the result path and emits pairs":
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{"reply": "delegated reply"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 4321)
    var kinds: seq[string] = @[]
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    let ans = fn(%*{"message": "gather news", "route": "gather",
      "triage_reason": "morning shape"},
      proc(kind: string, ev: JsonNode) = kinds.add(kind))
    assert ans["reply"].getStr() == "delegated reply"
    assert ans["iterations"].getInt() == 1
    assert "delegation" in kinds
    assert "worker_done" in kinds

  test "slice 10: a worker cost line reaches the observer before done":
    # End to end through the binder: the parent re-emits the child's
    # cost line with the observed pid and the worker identity, in
    # order, so the tracer (and the dashboard) see it on the turn.
    let costLine = makeChildLine("cost", "t_1", "t_2", "gather", 0,
        %*{"kind": "gather", "model": "m", "in": 7, "out": 3})
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{"reply": "delegated reply"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $costLine & "\n" & $doneLine & "\n", stderr: ""), pid: 4321)
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    discard fn(%*{"message": "gather news", "route": "gather"},
      proc(kind: string, ev: JsonNode) = seen.add((kind, copy(ev))))
    assert seen.len == 3
    assert seen[0].kind == "delegation"
    assert seen[1].kind == "cost"
    assert seen[1].ev["agent"].getStr() == "gather"
    assert seen[1].ev["pid"].getInt() == 4321
    assert seen[1].ev["trace_id"].getStr() == "t_1"
    assert seen[1].ev["in"].getInt() == 7
    assert seen[2].kind == "worker_done"

  test "timeout fails open with a marker and still emits the edge":
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: true, code: 124, stdout: "",
        stderr: ""), pid: 0)
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    let ans = fn(%*{"message": "gather news", "route": "gather"},
      proc(kind: string, ev: JsonNode) = seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    assert seen.len == 2
    assert seen[0].kind == "delegation"
    assert seen[1].kind == "delegation_error"
    assert seen[1].ev["error"].getStr() == "worker timed out"

  test "error-only exit 0 fails open instead of answering empty":
    let errLine = makeChildLine("error", "t_1", "t_2", "gather", 0,
        %*{"message": "boom"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $errLine & "\n", stderr: ""), pid: 0)
    var kinds: seq[string] = @[]
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    let ans = fn(%*{"message": "gather news", "route": "gather"},
      proc(kind: string, ev: JsonNode) = kinds.add(kind))
    assert ans["fail_open"].getBool(false)
    assert "worker_error" in kinds

  test "route mismatch never spawns the wrong worker":
    var spawned = false
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      spawned = true
      (res: ProcResult(timedOut: false, code: 0, stdout: "", stderr: ""),
        pid: 0)
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    let ans = fn(%*{"message": "brief me", "route": "brief"}, nil)
    assert ans["fail_open"].getBool(false)
    assert not spawned

  test "done without reply fails open":
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    let ans = fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert ans["fail_open"].getBool(false)

  test "whitespace-only reply fails open":
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{"reply": "   "})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    let ans = fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert ans["fail_open"].getBool(false)

suite "delegate slice 2b":

  test "workerRole reads the argv delegateArgv builds":
    let (isWorker, agent) = workerRole(delegateArgv("waku", "gather"))
    assert isWorker
    assert agent == "gather"

  test "workerRole reads the child's own commandLineParams":
    # Inside the child there is no argv[0]: the same flags arrive through
    # `commandLineParams`, so the scan never assumes a position.
    assert workerRole(@["--role", "worker", "--agent", "gather"]) ==
      (isWorker: true, agent: "gather")
    assert workerRole(@["--role", "worker"]) == (isWorker: true, agent: "")
    assert workerRole(@["chat"]) == (isWorker: false, agent: "")

  test "workerRole keeps the last role it reads":
    assert not workerRole(@["--role", "worker", "--role", "chat"]).isWorker
    assert workerRole(@["--role", "chat", "--role", "worker"]).isWorker

  test "extra agents ride the gate without touching builtins":
    assert workerAgents(@["plugin:x"], @["plugin:x"]) == @["plugin:x"]
    assert workerAgents(@["plugin:x"]) == @[]
    assert workerAgents(@["gather"], @["plugin:x"]) == @["gather"]

  test "T3: workerAgents keeps enabled agents with a worker":
    # `brief` (T3) is the second agent with a real worker: unknown names
    # stay out, order is kept, duplicates collapse.
    assert workerAgents(@[]) == @[]
    assert workerAgents(@["nope"]) == @[]
    assert workerAgents(@["brief", "gather", "gather"]) == @["brief",
      "gather"]

  test "no enabled worker means no delegate seam":
    let noSpawn: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      raise newException(CatchableError, "must not spawn")
    let ids = proc(): string = "t_1"
    assert liveDelegateFor(@[], "waku", ids, noSpawn).isNil
    assert liveDelegateFor(@["nope"], "waku", ids, noSpawn).isNil
    assert not liveDelegateFor(@["brief"], "waku", ids,
      noSpawn).isNil

  test "liveDelegateFor binds one agent and its guard still refuses others":
    var argvSeen: seq[seq[string]] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{"reply": "delegated"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      argvSeen.add(argv)
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 7)
    let fn = liveDelegateFor(@["gather"], "waku", proc(): string = "t_1",
      fake)
    assert not fn.isNil
    let refused = fn(%*{"message": "brief me", "route": "brief"}, nil)
    assert refused["fail_open"].getBool(false)
    assert argvSeen.len == 0
    let ans = fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert ans["reply"].getStr() == "delegated"
    assert argvSeen[0] == @["waku", "--role", "worker", "--agent", "gather"]

  test "live fn reads the trace id per call and mints a turn id per call":
    var traceId = "t_turn_one"
    var tasks: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "", "", "gather", 0,
        %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      tasks.add(parseJson(stdinText))
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let fn = makeLiveDelegateFn("gather", "waku", proc(): string = traceId,
      fake)
    discard fn(%*{"message": "one", "route": "gather"}, nil)
    traceId = "t_turn_two"
    discard fn(%*{"message": "two", "route": "gather"}, nil)
    assert tasks.len == 2
    assert tasks[0]["trace_id"].getStr() == "t_turn_one"
    assert tasks[1]["trace_id"].getStr() == "t_turn_two"
    for task in tasks:
      let turnId = task["turn_id"].getStr()
      assert turnId.startsWith("t_")
      assert turnId.len == 18
    assert tasks[0]["turn_id"].getStr() != tasks[1]["turn_id"].getStr()

  test "a missing trace id reader answers an empty id, never crashes":
    let doneLine = makeChildLine("done", "t_x", "t_y", "gather", 0,
        %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let fn = makeLiveDelegateFn("gather", "waku", nil, fake)
    assert fn(%*{"message": "x", "route": "gather"}, nil)["reply"].getStr() ==
      "ok"

## T19 (S1,S2): the child line names the worker's model. Empty is the
## default and means "inherit the parent's model", so the line stays byte
## for byte what it was — an override is opt-in on the wire, never a new
## shape an old worker would choke on.

suite "delegate T19 worker model override":

  test "the task line carries a model only when one is asked for":
    let plain = delegateTaskLine("t_1", "t_2", "gather news", "", 30000, 8)
    assert not plain.hasKey("model")
    let asked = delegateTaskLine("t_1", "t_2", "gather news", "", 30000, 8,
      model = "worker-model")
    assert asked["model"].getStr() == "worker-model"
    var err = ""
    assert parseTaskLine(asked, err)  # the override never breaks the wire

  test "the binder puts the override on the child line it spawns":
    var tasks: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
      %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      tasks.add(parseJson(stdinText))
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake,
      model = "worker-model")
    discard fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert tasks.len == 1
    assert tasks[0]["model"].getStr() == "worker-model"

  test "no override keeps the line free of a model key":
    var tasks: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
      %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      tasks.add(parseJson(stdinText))
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    discard fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert tasks.len == 1
    assert not tasks[0].hasKey("model")

  test "the live seam forwards the override to every worker it holds":
    var tasks: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
      %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      tasks.add(parseJson(stdinText))
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let fn = liveDelegateFor(@["gather"], "waku", proc(): string = "t_1",
      fake, model = "worker-model")
    discard fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert tasks.len == 1
    assert tasks[0]["model"].getStr() == "worker-model"

  test "one ledger row per delegated call, and it names the override":
    # T19 adds a name, not a charge: the override rides the same single
    # `cost` line L27 pinned, so the parent's mapping still yields one
    # cost pair and the tracer still books one row for it.
    let lines = @[
      makeChildLine("cost", "t_1", "t_2", "gather", 0,
        %*{"kind": "gather", "model": "worker-model", "in": 7,
           "out": 3}),
      makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{"reply": "ok"}),
    ]
    let pairs = delegateTracePairs(lines)
    var costs = 0
    for pair in pairs:
      if pair.kind == "cost":
        inc costs
        assert pair.ev["model"].getStr() == "worker-model"
    assert costs == 1

suite "delegate error visibility":
  test "a failing worker notifies delegation_error with the reason":
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 1, stdout: "",
        stderr: "boom"), pid: 0)
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    let ans = fn(%*{"message": "gather news", "route": "gather"},
      proc(kind: string, ev: JsonNode) = seen.add((kind, copy(ev))))
    assert ans.hasKey("fail_open")
    assert seen.len == 2
    assert seen[0].kind == "delegation"
    assert seen[1].kind == "delegation_error"
    assert seen[1].ev["agent"].getStr() == "gather"
    assert seen[1].ev["turn_id"].getStr() == "t_2"
    assert seen[1].ev["error"].getStr() == "worker exit code 1"

  test "a route mismatch stays silent: no edge, no error":
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      assert false, "must never spawn"
      (res: ProcResult(timedOut: false, code: 1, stdout: "",
        stderr: ""), pid: 0)
    var kinds: seq[string] = @[]
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    let ans = fn(%*{"message": "gather news", "route": "brief"},
      proc(kind: string, ev: JsonNode) = kinds.add(kind))
    assert ans.hasKey("fail_open")
    assert kinds.len == 0

## T17 (S1,S2): one `DelegateFn` in front of N agents. The dispatcher is
## the mechanism `liveDelegateFor` builds, pinned here with fake delegates
## so no second productive worker exists: each route reaches its own
## closure, and a route nothing owns fails open without spawning.

suite "delegate T17 multi-agent dispatcher":

  test "the dispatcher answers through the delegate its route names":
    var ran: seq[string] = @[]
    let gather: DelegateFn = proc(s: JsonNode, n: Observer): JsonNode =
      ran.add("gather")
      %*{"reply": "digest", "tool_calls": [], "iterations": 1}
    let brief: DelegateFn = proc(s: JsonNode, n: Observer): JsonNode =
      ran.add("brief")
      %*{"reply": "briefing", "tool_calls": [], "iterations": 1}
    let dispatch = makeDelegateDispatcher(@[(agent: "gather", fn: gather),
                                            (agent: "brief", fn: brief)])
    assert dispatch(%*{"message": "x", "route": "brief"},
      nil)["reply"].getStr() == "briefing"
    assert dispatch(%*{"message": "x", "route": "gather"},
      nil)["reply"].getStr() == "digest"
    assert ran == @["brief", "gather"]

  test "a route with no delegate fails open instead of guessing":
    var ran: seq[string] = @[]
    let gather: DelegateFn = proc(s: JsonNode, n: Observer): JsonNode =
      ran.add("gather")
      %*{"reply": "digest", "tool_calls": [], "iterations": 1}
    for missing in [%*{"message": "x", "route": "brief"},
                    %*{"message": "x"}]:
      let ans = makeDelegateDispatcher(@[(agent: "gather", fn: gather)])(
        missing, nil)
      assert ans["fail_open"].getBool(false)
    assert ran.len == 0

  test "a nil delegate in the table is skipped, never called":
    let gather: DelegateFn = proc(s: JsonNode, n: Observer): JsonNode =
      %*{"reply": "digest", "tool_calls": [], "iterations": 1}
    let dispatch = makeDelegateDispatcher(@[(agent: "brief", fn: nil),
                                            (agent: "gather", fn: gather)])
    assert dispatch(%*{"message": "x", "route": "brief"},
      nil)["fail_open"].getBool(false)
    assert dispatch(%*{"message": "x", "route": "gather"},
      nil)["reply"].getStr() == "digest"

  test "T3: the worker list holds gather and brief":
    # T17 is the dispatch mechanism, not a worker — but every name here
    # needs a real `--role worker` half, or the gate would offer a route
    # that cannot answer. `brief` (T3) is the second such half.
    assert delegateWorkers == @["gather", "brief"]
    assert workerAgents(@["brief", "gather", "nope"]) == @["brief",
      "gather"]

## T21-D (S10): read-only memory via `context`. The orchestrator fills the
## task line from gated retrieval, truncated and marked; the worker reads
## it as `mem_text` without opening a store. Empty keeps today.

suite "delegate T21-D memory context":

  test "truncateContext keeps short text and marks long text":
    assert truncateContext("short") == "short"
    assert truncateContext("") == ""
    let longText = "m".repeat(delegateMaxContextChars + 10)
    let cut = truncateContext(longText)
    assert cut.len == delegateMaxContextChars + "\n[truncated]".len
    assert cut.endsWith("[truncated]")
    assert cut.startsWith("m".repeat(10))

  test "the binder puts truncated retrieval on the child line it spawns":
    var tasks: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
      %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      tasks.add(parseJson(stdinText))
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let ctx: ContextFn = proc(msg: string): string = "memory for " & msg
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake,
      contextFn = ctx)
    discard fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert tasks.len == 1
    assert tasks[0]["context"].getStr() == "memory for gather news"

  test "a long retrieval truncates on the wire with its mark":
    var tasks: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
      %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      tasks.add(parseJson(stdinText))
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let ctx: ContextFn = proc(msg: string): string =
      "m".repeat(delegateMaxContextChars + 5)
    let fn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake,
      contextFn = ctx)
    discard fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert tasks.len == 1
    let sent = tasks[0]["context"].getStr()
    assert sent.endsWith("[truncated]")
    assert sent.len == delegateMaxContextChars + "\n[truncated]".len

  test "empty retrieval sends empty context and no fn keeps today":
    var tasks: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
      %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      tasks.add(parseJson(stdinText))
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let emptyCtx: ContextFn = proc(msg: string): string = ""
    let withEmpty = makeDelegateFn("gather", "waku", "t_1", "t_2", fake,
      contextFn = emptyCtx)
    discard withEmpty(%*{"message": "gather news", "route": "gather"}, nil)
    let withoutFn = makeDelegateFn("gather", "waku", "t_1", "t_2", fake)
    discard withoutFn(%*{"message": "gather news", "route": "gather"}, nil)
    assert tasks.len == 2
    assert tasks[0]["context"].getStr() == ""
    assert tasks[1]["context"].getStr() == ""

  test "the live seam forwards the context fn to the wire":
    var tasks: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
      %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      tasks.add(parseJson(stdinText))
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $doneLine & "\n", stderr: ""), pid: 0)
    let ctx: ContextFn = proc(msg: string): string = "ctx for " & msg
    let fn = liveDelegateFor(@["gather"], "waku", proc(): string = "t_1",
      fake, contextFn = ctx)
    discard fn(%*{"message": "gather news", "route": "gather"}, nil)
    assert tasks.len == 1
    assert tasks[0]["context"].getStr() == "ctx for gather news"

## T3 (S3,S4): the parent's write-back gate. The child proposes a graph,
## facts, trace events and tool intents; the parent validates the parcel it
## sent and the payload it got back, hands the reply plus the accepted facts
## to the binder, and fails open — empty answer, `delegation_error` — on
## anything it cannot vouch for. The orchestrator stays the only writer:
## nothing here opens `state.db`, and there is no compile or install call in
## this module at all, so a `.so` can only come from the human-gated path.

let gbGoodGraph = %*{
  "name": "mi-skill",
  "abi": 1,
  "tasks": ["tag1"],
  "nodes": [
    {"name": "summary", "kind": "llm", "inKeys": ["message"],
     "outKey": "reply", "needs": ["llm"],
     "prompt": "Resume {{message}}"}
  ]
}

let gbBadGraph = %*{"name": "", "abi": 1, "nodes": []}

proc gbParcel(): JsonNode =
  ## The parcel the parent sends a graph-builder: explicit goal, targets and
  ## curated context, the read-only allowlist, and `no_compile:true`.
  delegateGraphBuilderTaskLine("t_1", "t_2", "build mi-skill", "",
    %*{"kind": "skill", "slug": "mi-skill"},
    %*[{"name": "summary", "kind": "llm"}],
    %*{"mem_text": "hechos", "skill_md": "# Skill", "cards": []},
    30000, 8)

proc gbPayload(): JsonNode =
  ## What the worker's `done` carries for a healthy turn.
  makeGraphBuilderPayload("draft ready", gbGoodGraph,
    %*{"ok": true, "errors": []},
    %*[{"kind": "skill_graph", "slug": "mi-skill"}], %*[], %*[],
    %*{"kind": "skill_graph", "model": "child-model", "in": 5,
       "out": 7}, %*[])

proc gbState(): JsonNode =
  ## The graph node's state: the binder forwards the parent-curated pieces it
  ## was given, and the delegate puts them on the v2 wire unchanged.
  %*{"message": "build mi-skill", "route": "graph-builder:mi-skill",
     "triage_reason": "graph",
     "goal": {"kind": "skill", "slug": "mi-skill"},
     "targets": [{"name": "summary", "kind": "llm"}],
     "context_curated": {"mem_text": "hechos"}}

template gbRunner(doneLine: JsonNode, sent: untyped): WorkerRunner =
  ## One recording worker that answers `doneLine` and records the parcel it
  ## was handed on `sent` (a local `seq[JsonNode]` of the test).
  proc(argv: seq[string], stdinText: string,
      timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
    sent.add(parseJson(stdinText))
    (res: ProcResult(timedOut: false, code: 0,
      stdout: $doneLine & "\n", stderr: ""), pid: 4321)

proc gbErrors(seen: seq[tuple[kind: string, ev: JsonNode]]): seq[string] =
  ## Every `delegation_error` reason the binder emitted, in order.
  for pair in seen:
    if pair.kind == "delegation_error":
      result.add(pair.ev["error"].getStr())

suite "delegate T3 graph-builder write-back":

  test "the parent parcel is v2 with no_compile and the read allowlist":
    let parcel = gbParcel()
    var err = ""
    assert parseTaskLine(parcel, err)
    assert parcel["v"].getInt() == 2
    assert parcel["no_compile"].getBool()  # S4: the human still compiles
    assert parcel["capabilities"]["can_write"].len == 0
    var read: seq[string] = @[]
    for cap in parcel["capabilities"]["can_read"]:
      read.add(cap.getStr())
    assert read == @["validator_dryrun", "skillgen_dryrun"]
    assert parcel["goal"]["slug"].getStr() == "mi-skill"

  test "a v2 done with an ok report passes the reply and the facts":
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, gbPayload())
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert not ans.hasKey("fail_open")
    assert ans["reply"].getStr() == "draft ready"
    assert ans["facts_to_keep"][0]["slug"].getStr() == "mi-skill"
    assert ans["graph_json"]["name"].getStr() == "mi-skill"
    assert ans["validation_report"]["ok"].getBool()
    assert ans["tool_calls"].len == 0
    assert ans["iterations"].getInt() == 1
    assert gbErrors(seen).len == 0
    # The child was handed the parent's gate, not its own policy: the
    # curated pieces ride unchanged and the capabilities stay read-only.
    assert sent.len == 1
    assert sent[0]["v"].getInt() == 2
    assert sent[0]["no_compile"].getBool()
    assert sent[0]["capabilities"]["can_write"].len == 0
    assert sent[0]["goal"]["slug"].getStr() == "mi-skill"
    assert sent[0]["targets"].len == 1
    assert sent[0]["context_curated"]["mem_text"].getStr() == "hechos"
    # The payload's usage rides the existing cost line path: one pair, the
    # child's own numbers, booked by the orchestrator's tracer.
    var costs = 0
    for pair in seen:
      if pair.kind == "cost":
        inc costs
        assert pair.ev["in"].getInt() == 5
        assert pair.ev["out"].getInt() == 7
        assert pair.ev["kind"].getStr() == "skill_graph"
        assert pair.ev["agent"].getStr() == "graph-builder:mi-skill"
        assert pair.ev["trace_id"].getStr() == "t_1"
    assert costs == 1

  test "the child's own cost line is never booked twice":
    let costLine = makeChildLine("cost", "t_1", "t_2",
      "graph-builder:mi-skill", 0, %*{"kind": "skill_graph",
        "model": "child-model", "in": 5, "out": 7})
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, gbPayload())
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $costLine & "\n" & $doneLine & "\n", stderr: ""), pid: 0)
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      fake)
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert not ans.hasKey("fail_open")
    var costs = 0
    for pair in seen:
      if pair.kind == "cost":
        inc costs
    assert costs == 1

  test "a graph the validator refuses fails open with the reason":
    var payload = gbPayload()
    payload["graph_json"] = gbBadGraph
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    assert not ans.hasKey("reply")
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("graph_json")

  test "a payload that asks to compile fails open":
    var payload = gbPayload()
    payload["no_compile"] = %false
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("compile")

  test "non-empty tool_intents fail open":
    var payload = gbPayload()
    payload["tool_intents"] = %*[{"name": "skillinstall",
      "arg": "mi-skill"}]
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("tool_intents")

  test "a payload that widens its capabilities fails open":
    var payload = gbPayload()
    payload["capabilities"] = %*{"can_read": ["skillgen_dryrun"],
      "can_write": ["skillinstall"]}
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("can_write")

  test "a parcel without no_compile fails open before anything is kept":
    var parcel = gbParcel()
    parcel.delete("no_compile")
    let wb = graphBuilderWriteBack(parcel, gbPayload())
    assert not wb.ok
    assert wb.error.contains("no_compile")
    assert wb.factsToKeep.len == 0
    assert wb.traceEvents.len == 0
    var off = gbParcel()
    off["no_compile"] = %false
    assert not graphBuilderWriteBack(off, gbPayload()).ok

  test "a parcel that grants writes or unknown reads fails open":
    var written = gbParcel()
    written["capabilities"]["can_write"] = %*["skillinstall"]
    let w = graphBuilderWriteBack(written, gbPayload())
    assert not w.ok
    assert w.error.contains("can_write")
    var unknown = gbParcel()
    unknown["capabilities"]["can_read"] = %*["skillinstall"]
    let u = graphBuilderWriteBack(unknown, gbPayload())
    assert not u.ok
    assert u.error.contains("can_read")

  test "an invalid or unhappy validation_report fails open":
    var shaped = gbPayload()
    shaped["validation_report"] = %*{"errors": []}
    let s = graphBuilderWriteBack(gbParcel(), shaped)
    assert not s.ok
    assert s.error.contains("validation_report")
    var unhappy = gbPayload()
    unhappy["validation_report"] = %*{"ok": false,
      "errors": ["cycle at node 'summary'"]}
    let h = graphBuilderWriteBack(gbParcel(), unhappy)
    assert not h.ok
    assert h.error.contains("validation_report")

  test "a blank reply fails open at the gate":
    var payload = gbPayload()
    payload["reply"] = %"  "
    let wb = graphBuilderWriteBack(gbParcel(), payload)
    assert not wb.ok
    assert wb.error.contains("answered nothing")
    assert wb.factsToKeep.len == 0

  test "proposed trace events ride the mapped trace path":
    var payload = gbPayload()
    payload["trace_events"] = %*[
      {"type": "event", "payload": {"kind": "node_end",
        "node": "summary"}},
      {"type": "cost", "payload": {"in": 1, "out": 1}},
      {"type": "nope", "payload": {}},
      "not-an-event"
    ]
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert not ans.hasKey("fail_open")
    var kinds: seq[string] = @[]
    var costs = 0
    for pair in seen:
      kinds.add(pair.kind)
      if pair.kind == "cost":
        inc costs
    assert "node_end" in kinds
    assert costs == 1  # the payload usage only: a proposed cost is dropped
    assert ans["trace_events"].len == 1
    assert ans["trace_events_dropped"].getInt() == 3

## T7 (S2,S3,S4): the advisories, hardened. The parcel's capabilities
## must equal the allowlist exactly, the parcel slug must match the
## route, compile intent is refused at any depth, and a parcel-named
## model pins the reported models.

suite "delegate T7 hardening":
  test "a parcel without capabilities or with a partial read fails open":
    var missing = gbParcel()
    missing.delete("capabilities")
    let m = graphBuilderWriteBack(missing, gbPayload())
    assert not m.ok
    assert m.error.contains("capabilities")
    var partial = gbParcel()
    partial["capabilities"] = %*{"can_read": ["validator_dryrun"],
      "can_write": []}
    let q = graphBuilderWriteBack(partial, gbPayload())
    assert not q.ok
    assert q.error.contains("exactly")
    var extra = gbParcel()
    extra["capabilities"] = %*{"can_read": ["validator_dryrun",
      "skillgen_dryrun", "skillinstall"], "can_write": []}
    let x = graphBuilderWriteBack(extra, gbPayload())
    assert not x.ok
    assert x.error.contains("exactly") or x.error.contains("allows only")

  test "a parcel for another slug fails open on its route":
    var state = gbState()
    state["route"] = %"graph-builder:other-skill"
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, gbPayload())
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:other-skill", "waku", "t_1",
      "t_2", gbRunner(doneLine, sent))
    let ans = fn(state, proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("does not match route")

  test "a done line stamped for another route fails open":
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:other-skill", 0, gbPayload())
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("done agent")

  test "a nested compile ask inside graph_json fails open":
    var payload = gbPayload()
    var nested = copy(payload["graph_json"])
    nested["extra"] = %*{"skillinstall": true}
    payload["graph_json"] = nested
    let wb = graphBuilderWriteBack(gbParcel(), payload)
    assert not wb.ok
    assert wb.error.contains("compiling")

  test "a reported model that is not the parcel model fails open":
    var payload = gbPayload()
    payload["usage"] = %*{"kind": "skill_graph", "model": "other-model",
      "in": 5, "out": 7}
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent), model = "asked-model")
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("usage.model")
    assert sent.len == 1
    assert sent[0]["model"].getStr() == "asked-model"

  test "a cost line that names another model fails open":
    let costLine = makeChildLine("cost", "t_1", "t_2",
      "graph-builder:mi-skill", 0, %*{"kind": "skill_graph",
        "model": "other-model", "in": 5, "out": 7})
    var payload = gbPayload()
    payload["usage"] = %*{"kind": "skill_graph", "model": "asked-model",
      "in": 5, "out": 7}
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0,
        stdout: $costLine & "\n" & $doneLine & "\n", stderr: ""), pid: 0)
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      fake, model = "asked-model")
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("cost model")

  test "the asked model riding the usage passes":
    var payload = gbPayload()
    payload["usage"] = %*{"kind": "skill_graph", "model": "asked-model",
      "in": 5, "out": 7}
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1", "t_2",
      gbRunner(doneLine, sent), model = "asked-model")
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert not ans.hasKey("fail_open")
    assert gbErrors(seen).len == 0

## T4 (S5): the same turn spoken as minimal A2A. Phase 1 adds no network:
## the parent frames the `v=2` parcel as one JSON-RPC 2.0 `message/send`
## request, the supervisor writes the request's `params` (the parcel
## itself, so the child contract never changes), and the supervised turn
## is read back as a `tasks/get` task: the `done` artifacts, the events and
## the cost. `tasks/cancel` is the supervisor's own kill path, and any
## non-completed task fails open with a `delegation_error` and no reply.
## The T3 gate still decides what a completed turn may keep.

suite "delegate T4 A2A stdio mapping":

  test "message/send carries the v2 parcel as its params":
    let parcel = gbParcel()
    let req = makeA2aMessageSend("t_2", parcel)
    assert req["jsonrpc"].getStr() == "2.0"
    assert req["id"].getStr() == "t_2"
    assert req["method"].getStr() == "message/send"
    var err = ""
    assert parseTaskLine(req["params"], err), err
    assert req["params"]["v"].getInt() == 2
    assert req["params"]["goal"]["slug"].getStr() == "mi-skill"
    assert req["params"]["targets"][0]["name"].getStr() == "summary"
    assert req["params"]["context_curated"]["mem_text"].getStr() == "hechos"
    assert req["params"]["capabilities"]["can_write"].len == 0
    assert req["params"]["budget"]["max_tool_calls"].getInt() == 8
    assert req["params"]["no_compile"].getBool()  # S4 stays the parent's
    # The supervisor writes the request's params: the line the child reads
    # is the same v2 parcel a v1/v2 reader already knew.
    assert a2aSendParcel(req) == parcel
    assert a2aSendParcel(%*{"jsonrpc": "2.0", "method": "tasks/get"}) ==
      %*{}
    assert a2aSendParcel(%*{"jsonrpc": "1.0", "method": "message/send",
      "params": {"v": 2}}) == %*{}

  test "tasks/get reads the supervised turn back as done, events and cost":
    let lines = @[
      makeChildLine("event", "t_1", "t_2", "graph-builder:mi-skill",
        4321, %*{"kind": "node_end", "node": "summary"}),
      makeChildLine("cost", "t_1", "t_2", "graph-builder:mi-skill",
        4321, %*{"kind": "skill_graph", "in": 5, "out": 7}),
      makeChildLine("done", "t_1", "t_2", "graph-builder:mi-skill",
        4321, gbPayload())]
    let task = a2aTaskFromOutcome("t_2",
      WorkerOutcome(exitCode: 0, childLines: lines, pid: 4321))
    assert task["id"].getStr() == "t_2"
    assert task["status"]["state"].getStr() == "completed"
    assert task["artifacts"]["reply"].getStr() == "draft ready"
    assert task["artifacts"]["graph_json"]["name"].getStr() == "mi-skill"
    assert task["events"].len == 1
    assert task["events"][0]["node"].getStr() == "summary"
    assert task["cost"].len == 1
    assert task["cost"][0]["in"].getInt() == 5
    assert task["cost"][0]["out"].getInt() == 7
    # get and cancel name the task the turn minted.
    let get = makeA2aTasksGet("t_1", "t_2")
    assert get["jsonrpc"].getStr() == "2.0"
    assert get["method"].getStr() == "tasks/get"
    assert get["params"]["id"].getStr() == "t_2"
    assert makeA2aTasksCancel("t_1", "t_2")["method"].getStr() ==
      "tasks/cancel"
    for meth in ["message/send", "tasks/get", "tasks/cancel"]:
      assert isA2aMethod(meth)
    assert not isA2aMethod("tasks/send")
    assert not isA2aMethod("")

  test "a task state nothing can name never reads as completed":
    let task = makeA2aTask("t_2", "done", newJString("nope"), %*{},
      %*{})
    assert task["status"]["state"].getStr() == "failed"
    assert task["artifacts"] == %*{}
    assert task["events"].len == 0
    assert task["cost"].len == 0

  test "the delegate writes the request's parcel on the supervised stdio":
    var sent: seq[JsonNode] = @[]
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, gbPayload())
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1",
      "t_2", gbRunner(doneLine, sent))
    let ans = fn(gbState(), nil)
    assert ans["reply"].getStr() == "draft ready"
    assert sent.len == 1
    var err = ""
    assert parseTaskLine(sent[0], err), err
    assert sent[0]["v"].getInt() == 2
    assert sent[0]["no_compile"].getBool()
    assert sent[0]["capabilities"]["can_write"].len == 0
    assert sent[0]["goal"]["slug"].getStr() == "mi-skill"

  test "a cancel on the kill path fails open with a delegation_error":
    var sent: seq[JsonNode] = @[]
    let killed: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      sent.add(parseJson(stdinText))
      (res: ProcResult(timedOut: true, code: 124, stdout: "", stderr: ""),
        pid: 4321)
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1",
      "t_2", killed)
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    assert not ans.hasKey("reply")  # no reply: the turn answers nothing
    assert sent.len == 1
    var kinds: seq[string] = @[]
    for pair in seen:
      kinds.add(pair.kind)
    assert kinds[0] == "delegation"
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].startsWith("A2A task canceled: ")
    assert errors[0].contains("worker timed out")
    let canceled = a2aTaskFromOutcome("t_2",
      WorkerOutcome(timedOut: true, exitCode: 124, shouldFailOpen: true,
        error: "worker timed out", pid: 4321))
    assert canceled["status"]["state"].getStr() == "canceled"
    assert canceled["artifacts"] == %*{}
    assert canceled["events"].len == 0

  test "failed supervision names the A2A state and the supervisor reason":
    let refused: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 2, stdout: "",
        stderr: "boom"), pid: 0)
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1",
      "t_2", refused)
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0] == "A2A task failed: worker exit code 2"

  test "a graph-builder that answers nothing reads as a failed task":
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, %*{"reply": "  "})
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1",
      "t_2", gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    assert gbErrors(seen) == @["A2A task failed: no reply"]

  test "the A2A path keeps the T3 no_compile gate":
    var payload = gbPayload()
    payload["no_compile"] = %false
    let doneLine = makeChildLine("done", "t_1", "t_2",
      "graph-builder:mi-skill", 0, payload)
    var sent: seq[JsonNode] = @[]
    var seen: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let fn = makeDelegateFn("graph-builder:mi-skill", "waku", "t_1",
      "t_2", gbRunner(doneLine, sent))
    let ans = fn(gbState(), proc(kind: string, ev: JsonNode) =
      seen.add((kind, copy(ev))))
    assert ans["fail_open"].getBool(false)
    assert not ans.hasKey("graph_json")
    let errors = gbErrors(seen)
    assert errors.len == 1
    assert errors[0].contains("compile")
    # The parcel the parent put on the wire still promised no_compile: the
    # gate refuses the child's revocation, not the parent's own promise.
    assert sent.len == 1
    assert sent[0]["no_compile"].getBool()
