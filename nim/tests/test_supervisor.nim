## T1.2 RED: spawn and supervise workers with timeout/kill + fail-open.
## Pure decision plus injected runner; no real sleep or network.

import std/json
import std/os
import std/strutils
import std/unittest

import ../src/a2a
import ../src/delegation
import ../src/supervisor
import ../src/tools

suite "supervisor T1.2":

  test "timeout fails open":
    let task = makeTaskLine("t_1", "t_2", "gather news", "", 50, 8)
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: true, code: 124, stdout: "", stderr: ""),
       pid: 0)
    let outcome = runWorker(@["waku", "--role", "worker"], task, 1, fake)
    assert outcome.timedOut
    assert outcome.shouldFailOpen

  test "non-zero exit fails open":
    let task = makeTaskLine("t_1", "t_2", "gather news", "", 30000, 8)
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 1, stdout: "", stderr: "boom"),
       pid: 0)
    let outcome = runWorker(@["waku"], task, 20, fake)
    assert not outcome.timedOut
    assert outcome.shouldFailOpen

  test "malformed-only output fails open":
    let task = makeTaskLine("t_1", "t_2", "gather news", "", 30000, 8)
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0, stdout: "not json\n",
        stderr: ""), pid: 0)
    let outcome = runWorker(@["waku"], task, 20, fake)
    assert outcome.malformed == 1
    assert outcome.shouldFailOpen

  test "done line does not fail open":
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0, stdout: $doneLine & "\n",
        stderr: ""), pid: 0)
    let task = makeTaskLine("t_1", "t_2", "gather news", "", 30000, 8)
    let outcome = runWorker(@["waku"], task, 20, fake)
    assert not outcome.shouldFailOpen
    assert outcome.childLines.len == 1

  test "observed pid stamps child lines and outcome":
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 0,
        %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0, stdout: $doneLine & "\n",
        stderr: ""), pid: 4321)
    let task = makeTaskLine("t_1", "t_2", "gather news", "", 30000, 8)
    let outcome = runWorker(@["waku"], task, 20, fake)
    assert not outcome.shouldFailOpen
    assert outcome.pid == 4321
    assert outcome.childLines.len == 1
    assert outcome.childLines[0]["pid"].getInt() == 4321

  test "parent pid wins over child pid":
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 111,
        %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0, stdout: $doneLine & "\n",
        stderr: ""), pid: 4321)
    let task = makeTaskLine("t_1", "t_2", "gather news", "", 30000, 8)
    let outcome = runWorker(@["waku"], task, 20, fake)
    assert outcome.childLines[0]["pid"].getInt() == 4321

  test "zero observed keeps child value":
    let doneLine = makeChildLine("done", "t_1", "t_2", "gather", 111,
        %*{"reply": "ok"})
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: false, code: 0, stdout: $doneLine & "\n",
        stderr: ""), pid: 0)
    let task = makeTaskLine("t_1", "t_2", "gather news", "", 30000, 8)
    let outcome = runWorker(@["waku"], task, 20, fake)
    assert outcome.pid == 0
    assert outcome.childLines[0]["pid"].getInt() == 111

  test "timeout keeps observed pid":
    let task = makeTaskLine("t_1", "t_2", "gather news", "", 50, 8)
    let fake: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
      (res: ProcResult(timedOut: true, code: 124, stdout: "", stderr: ""),
       pid: 4321)
    let outcome = runWorker(@["waku", "--role", "worker"], task, 1, fake)
    assert outcome.timedOut
    assert outcome.shouldFailOpen
    assert outcome.pid == 4321

suite "a2a T6 parent runner":
  test "gate off keeps the stdio runner byte for byte":
    var called = false
    let fallback: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] =
      called = true
      (res: ProcResult(timedOut: false, code: 0, stdout: "stdio",
        stderr: ""), pid: 7)
    let runner = makeA2aWorkerRunner(fallback = fallback)
    let answer = runner(@["/bin/true", "graph-builder:x"], "{}", 5)
    check called
    check answer.res.stdout == "stdio"
    check answer.pid == 7

  test "gate on but another worker stays stdio":
    putEnv(a2aHttpEnv, "1")
    defer: delEnv(a2aHttpEnv)
    var called = false
    let fallback: WorkerRunner = proc(argv: seq[string], stdinText: string,
        timeoutSec: int): tuple[res: ProcResult, pid: int] =
      called = true
      (res: ProcResult(timedOut: false, code: 0, stdout: "stdio",
        stderr: ""), pid: 0)
    let runner = makeA2aWorkerRunner(fallback = fallback)
    discard runner(@["/bin/true", "gather"], "{}", 5)
    check called

  test "gate on: the exchange carries the parcel and its answer comes back":
    putEnv(a2aHttpEnv, "1")
    defer: delEnv(a2aHttpEnv)
    var seenBody = ""
    var seenPort = 0
    var seenToken = ""
    let exchange: A2aExchangeFn = proc(port: int, token, body: string,
        timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
        err: string] =
      seenPort = port
      seenToken = token
      seenBody = body
      (ok: true, lines: @[%*{"type": "event", "payload": {"k": 1}},
        %*{"type": "done", "payload": {"reply": "ok"}}], err: "")
    let runner = makeA2aWorkerRunner(exchange = exchange,
      reservePort = proc(): int = 45678,
      mintToken = proc(): string = "tok")
    let answer = runner(@["sh", "-c", "cat >/dev/null",
      "graph-builder:demo"], "{\"turn_id\":\"t1\"}", 5)
    check seenPort == 45678
    check seenToken == "tok"
    check seenBody == a2aRequestBody("{\"turn_id\":\"t1\"}")
    check answer.res.code == 0
    check "\"type\":\"done\"" in answer.res.stdout
    check answer.pid > 0

  test "a failed exchange reads the child stdio answer":
    putEnv(a2aHttpEnv, "1")
    defer: delEnv(a2aHttpEnv)
    let exchange: A2aExchangeFn = proc(port: int, token, body: string,
        timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
        err: string] =
      (ok: false, lines: @[], err: "refused")
    let runner = makeA2aWorkerRunner(exchange = exchange,
      reservePort = proc(): int = 45679,
      mintToken = proc(): string = "tok")
    let answer = runner(@["sh", "-c",
      "cat >/dev/null; printf '{\"type\":\"done\",\"payload\":{\"reply\":\"stdio\"}}\\n'",
      "graph-builder:demo"], "{}", 5)
    check answer.res.code == 0
    check "stdio" in answer.res.stdout

  test "a failed exchange with no child answer reports it":
    putEnv(a2aHttpEnv, "1")
    defer: delEnv(a2aHttpEnv)
    let exchange: A2aExchangeFn = proc(port: int, token, body: string,
        timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
        err: string] =
      (ok: false, lines: @[], err: "refused")
    let runner = makeA2aWorkerRunner(exchange = exchange,
      reservePort = proc(): int = 45680,
      mintToken = proc(): string = "tok")
    let answer = runner(@["sh", "-c", "cat >/dev/null",
      "graph-builder:demo"], "{}", 5)
    check answer.res.code == 0
    check answer.res.stdout.len == 0
    check "a2a exchange failed" in answer.res.stderr

  test "an exchange that raises OSError still reads the child stdio answer":
    putEnv(a2aHttpEnv, "1")
    defer: delEnv(a2aHttpEnv)
    let exchange: A2aExchangeFn = proc(port: int, token, body: string,
        timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
        err: string] =
      raise newException(OSError, "socket gone")
    let runner = makeA2aWorkerRunner(exchange = exchange,
      reservePort = proc(): int = 45681,
      mintToken = proc(): string = "tok")
    let answer = runner(@["sh", "-c",
      "cat >/dev/null; printf '{\"type\":\"done\",\"payload\":{\"reply\":\"stdio\"}}\n'",
      "graph-builder:demo"], "{}", 5)
    check answer.res.code == 0
    check "stdio" in answer.res.stdout

  test "a failed exchange that reads stdio marks the fallback on stderr":
    putEnv(a2aHttpEnv, "1")
    defer: delEnv(a2aHttpEnv)
    let exchange: A2aExchangeFn = proc(port: int, token, body: string,
        timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
        err: string] =
      (ok: false, lines: @[], err: "peer-junk-xyz")
    let runner = makeA2aWorkerRunner(exchange = exchange,
      reservePort = proc(): int = 45682,
      mintToken = proc(): string = "tok")
    let answer = runner(@["sh", "-c",
      "cat >/dev/null; printf '{\"type\":\"done\",\"payload\":{\"reply\":\"stdio\"}}\n'",
      "graph-builder:demo"], "{}", 5)
    check answer.res.code == 0
    check "stdio" in answer.res.stdout
    check "a2a fallback to stdio" in answer.res.stderr
    check "peer-junk-xyz" notin answer.res.stderr
