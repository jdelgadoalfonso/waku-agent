## T1.2 RED: spawn and supervise workers with timeout/kill + fail-open.
## Pure decision plus injected runner; no real sleep or network.

import std/json
import std/os
import std/strutils
import std/times
import std/unittest

import ../src/a2a
import ../src/delegation
import ../src/supervisor
import ../src/tools

proc writeExecPipe(path, body: string) =
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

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

  test "a timed-out real child is killed and reaped, not zombied":
    # Live 2026-12-10: the timeout path killed the brief worker and
    # abandoned it, leaving a defunct child under the dashboard.
    let (res, pid) = stdioWorkerRunner(@["sleep", "30"], "x\n", 1)
    assert res.timedOut
    assert res.code == 124
    assert pid > 0
    when defined(linux):
      assert not dirExists("/proc/" & $pid)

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

when defined(posix):
  ## Unix selection pins (T3, S2/S3/S4): `WAKU_A2A_UNIX` on top of the
  ## phase-2 gate mints a path in a pre-created private dir, hands
  ## path + token to the child env, drives `a2aExchangeUnix`, and the
  ## deferred cleanup removes dir + socket on every exit.

  proc t3Minted(label: string): tuple[base, dir, path: string] =
    let base = getTempDir() / ("waku-a2a-t3-" & label)
    let dir = base / "minted"
    createDir(dir)
    (base: base, dir: dir, path: dir / "s.sock")

  proc t3RemoveBase(base: string) =
    try:
      removeDir(base / "minted")
    except OSError:
      discard
    try:
      removeDir(base)
    except OSError:
      discard

  suite "a2a unix parent runner (T3)":
    test "unix selected: exchange carries path, token and parcel; dir cleaned":
      putEnv(a2aHttpEnv, "1")
      putEnv(a2aUnixEnv, "1")
      defer:
        delEnv(a2aHttpEnv)
        delEnv(a2aUnixEnv)
      let minted = t3Minted("ok")
      defer: t3RemoveBase(minted.base)
      var seenPath = ""
      var seenToken = ""
      var seenBody = ""
      var tcpCalled = false
      var reserveCalled = false
      let exchange: A2aExchangeFn = proc(port: int, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        tcpCalled = true
        (ok: false, lines: @[], err: "tcp must not run")
      let reserve: A2aPortFn = proc(): int =
        reserveCalled = true
        45678
      let unixExchange: A2aUnixExchangeFn = proc(path, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        seenPath = path
        seenToken = token
        seenBody = body
        (ok: true, lines: @[%*{"type": "event", "payload": {"k": 1}},
          %*{"type": "done", "payload": {"reply": "ok"}}], err: "")
      let mintPathFn: A2aPathFn = proc(): string = minted.path
      let runner = makeA2aWorkerRunner(exchange = exchange,
        reservePort = reserve,
        mintToken = proc(): string = "tok-unix",
        mintPath = mintPathFn, unixExchange = unixExchange)
      let answer = runner(@["sh", "-c", "cat >/dev/null",
        "graph-builder:demo"], "{\"turn_id\":\"t1\"}", 5)
      check seenPath == minted.path
      check seenToken == "tok-unix"
      check seenBody == a2aRequestBody("{\"turn_id\":\"t1\"}")
      check not tcpCalled
      check not reserveCalled
      check answer.res.code == 0
      check "\"type\":\"done\"" in answer.res.stdout
      check answer.pid > 0
      check not dirExists(minted.dir)

    test "unix env handoff: fail-soft exchange reads child stdout, marker, cleanup":
      putEnv(a2aHttpEnv, "1")
      putEnv(a2aUnixEnv, "1")
      defer:
        delEnv(a2aHttpEnv)
        delEnv(a2aUnixEnv)
      let minted = t3Minted("handoff")
      defer: t3RemoveBase(minted.base)
      var seenPath = ""
      let unixExchange: A2aUnixExchangeFn = proc(path, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        seenPath = path
        (ok: false, lines: @[], err: "refused-unix")
      let mintPathFn: A2aPathFn = proc(): string = minted.path
      let runner = makeA2aWorkerRunner(
        mintToken = proc(): string = "tok-unix",
        mintPath = mintPathFn, unixExchange = unixExchange)
      let answer = runner(@["sh", "-c",
        "cat >/dev/null; echo \"$WAKU_A2A_SOCK\"",
        "graph-builder:demo"], "{}", 5)
      check seenPath == minted.path
      check answer.res.code == 0
      check answer.res.stdout.strip() == minted.path
      check "a2a fallback to stdio" in answer.res.stderr
      check "refused-unix" notin answer.res.stderr
      check not dirExists(minted.dir)

    test "unix gate alone does nothing without the http gate":
      delEnv(a2aHttpEnv)
      putEnv(a2aUnixEnv, "1")
      defer: delEnv(a2aUnixEnv)
      var fallbackCalled = false
      var mintCalled = false
      var unixCalled = false
      let fallback: WorkerRunner = proc(argv: seq[string], stdinText: string,
          timeoutSec: int): tuple[res: ProcResult, pid: int] =
        fallbackCalled = true
        (res: ProcResult(timedOut: false, code: 0,
          stdout: "stdio-unix-gate-off", stderr: ""), pid: 7)
      let mintPathFn: A2aPathFn = proc(): string =
        mintCalled = true
        "/tmp/waku-a2a-t3-never/s.sock"
      let unixExchange: A2aUnixExchangeFn = proc(path, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        unixCalled = true
        (ok: true, lines: @[], err: "")
      let runner = makeA2aWorkerRunner(fallback = fallback,
        mintToken = proc(): string = "tok-unix",
        mintPath = mintPathFn, unixExchange = unixExchange)
      let answer = runner(@["/bin/true", "graph-builder:demo"], "{}", 5)
      check fallbackCalled
      check not mintCalled
      check not unixCalled
      check answer.res.stdout == "stdio-unix-gate-off"
      check answer.pid == 7

    test "mint path OSError falls back to stdio without raising":
      putEnv(a2aHttpEnv, "1")
      putEnv(a2aUnixEnv, "1")
      defer:
        delEnv(a2aHttpEnv)
        delEnv(a2aUnixEnv)
      var fallbackCalled = false
      var unixCalled = false
      let fallback: WorkerRunner = proc(argv: seq[string], stdinText: string,
          timeoutSec: int): tuple[res: ProcResult, pid: int] =
        fallbackCalled = true
        (res: ProcResult(timedOut: false, code: 0,
          stdout: "stdio-mint-fail", stderr: ""), pid: 3)
      let mintPathFn: A2aPathFn = proc(): string =
        raise newException(OSError, "no private dir")
      let unixExchange: A2aUnixExchangeFn = proc(path, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        unixCalled = true
        (ok: true, lines: @[], err: "")
      let runner = makeA2aWorkerRunner(fallback = fallback,
        mintToken = proc(): string = "tok-unix",
        mintPath = mintPathFn, unixExchange = unixExchange)
      let answer = runner(@["/bin/true", "graph-builder:demo"], "{}", 5)
      check fallbackCalled
      check not unixCalled
      check answer.res.stdout == "stdio-mint-fail"
      check answer.pid == 3

    test "mint path ValueError (too-long path) falls back to stdio":
      putEnv(a2aHttpEnv, "1")
      putEnv(a2aUnixEnv, "1")
      defer:
        delEnv(a2aHttpEnv)
        delEnv(a2aUnixEnv)
      var fallbackCalled = false
      var unixCalled = false
      let fallback: WorkerRunner = proc(argv: seq[string], stdinText: string,
          timeoutSec: int): tuple[res: ProcResult, pid: int] =
        fallbackCalled = true
        (res: ProcResult(timedOut: false, code: 0,
          stdout: "stdio-long-path", stderr: ""), pid: 3)
      let mintPathFn: A2aPathFn = proc(): string =
        raise newException(ValueError, "path too long")
      let unixExchange: A2aUnixExchangeFn = proc(path, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        unixCalled = true
        (ok: true, lines: @[], err: "")
      let runner = makeA2aWorkerRunner(fallback = fallback,
        mintToken = proc(): string = "tok-unix",
        mintPath = mintPathFn, unixExchange = unixExchange)
      let answer = runner(@["/bin/true", "graph-builder:demo"], "{}", 5)
      check fallbackCalled
      check not unixCalled
      check answer.res.stdout == "stdio-long-path"

    test "spawn failure is code 127 and still cleans the minted dir":
      putEnv(a2aHttpEnv, "1")
      putEnv(a2aUnixEnv, "1")
      defer:
        delEnv(a2aHttpEnv)
        delEnv(a2aUnixEnv)
      let minted = t3Minted("spawn-fail")
      defer: t3RemoveBase(minted.base)
      var unixCalled = false
      let unixExchange: A2aUnixExchangeFn = proc(path, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        unixCalled = true
        (ok: true, lines: @[], err: "")
      let mintPathFn: A2aPathFn = proc(): string = minted.path
      let runner = makeA2aWorkerRunner(
        mintToken = proc(): string = "tok-unix",
        mintPath = mintPathFn, unixExchange = unixExchange)
      let answer = runner(@["/nonexistent/waku-a2a-missing",
        "graph-builder:demo"], "{}", 5)
      check answer.res.code == 127
      check not answer.res.timedOut
      check answer.pid == 0
      check not unixCalled
      check not dirExists(minted.dir)

    test "tcp mode clears a stray parent WAKU_A2A_SOCK from the child env":
      putEnv(a2aHttpEnv, "1")
      delEnv(a2aUnixEnv)
      putEnv(a2aSockEnv, "/tmp/waku-stray.sock")
      defer:
        delEnv(a2aHttpEnv)
        delEnv(a2aSockEnv)
      let exchange: A2aExchangeFn = proc(port: int, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        (ok: false, lines: @[], err: "refused-tcp")
      let runner = makeA2aWorkerRunner(exchange = exchange,
        reservePort = proc(): int = 45683,
        mintToken = proc(): string = "tok")
      let answer = runner(@["sh", "-c",
        "cat >/dev/null; printf 'SOCK=[%s] PORT=[%s]\\n' " &
          "\"$WAKU_A2A_SOCK\" \"$WAKU_A2A_PORT\"",
        "graph-builder:demo"], "{}", 5)
      check answer.res.stdout.strip() == "SOCK=[] PORT=[45683]"
      check "a2a fallback to stdio" in answer.res.stderr

    test "unix mode clears a stray parent WAKU_A2A_PORT from the child env":
      putEnv(a2aHttpEnv, "1")
      putEnv(a2aUnixEnv, "1")
      putEnv(a2aPortEnv, "9999")
      defer:
        delEnv(a2aHttpEnv)
        delEnv(a2aUnixEnv)
        delEnv(a2aPortEnv)
      let minted = t3Minted("port-clear")
      defer: t3RemoveBase(minted.base)
      let unixExchange: A2aUnixExchangeFn = proc(path, token, body: string,
          timeoutMs: int): tuple[ok: bool, lines: seq[JsonNode],
          err: string] =
        (ok: false, lines: @[], err: "refused-unix")
      let mintPathFn: A2aPathFn = proc(): string = minted.path
      let runner = makeA2aWorkerRunner(
        mintToken = proc(): string = "tok-unix",
        mintPath = mintPathFn, unixExchange = unixExchange)
      let answer = runner(@["sh", "-c",
        "cat >/dev/null; printf 'SOCK=[%s] PORT=[%s]\\n' " &
          "\"$WAKU_A2A_SOCK\" \"$WAKU_A2A_PORT\"",
        "graph-builder:demo"], "{}", 5)
      check answer.res.stdout.strip() ==
        "SOCK=[" & minted.path & "] PORT=[]"
      check not dirExists(minted.dir)

suite "supervisor stdio flood (PIPE)":

  test "feeding a large stdin while the child floods stdout does not deadlock":
    # The child floods stdout past the pipe buffer BEFORE reading any
    # stdin, and the task parcel is larger than the stdin pipe buffer.
    # A runner that writes stdin first (blocking) and only then waits
    # and drains never makes progress: the write blocks because the
    # child is not reading, the child blocks because nobody drains.
    let dir = getTempDir() / "waku-supervisor-stdin-flood"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let scriptPath = dir / "floodthenread"
    writeExecPipe(scriptPath, """#!/bin/sh
head -c 1000000 /dev/zero
cat >/dev/null
echo STDIN-DONE
exit 0
""")
    let started = epochTime()
    let (res, pid) = stdioWorkerRunner(@[scriptPath],
      repeat("x", 1_000_000), 20)
    let elapsed = epochTime() - started
    assert pid > 0
    assert not res.timedOut, "worker was killed, not drained"
    assert res.code == 0
    assert "STDIN-DONE" in res.stdout
    assert elapsed < 20.0, "flood took " & $elapsed & "s"
    removeDir(dir)
