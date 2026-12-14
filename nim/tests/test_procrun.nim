## procrun (PIPE cluster, OCR slice 4): the one subprocess seam.
##
## Every shape here deadlocked or hung under the old sequential
## poll-then-readAll runners: a child flooding both pipes past the
## OS buffer, a child that never exits, a big stdin fed while the
## child floods stdout before reading, and an exited child whose
## grandchild keeps the pipe open and chatty. Wall-clock asserts
## carry generous margins — only the deadlock can trip them.

import std/os
import std/strutils
import std/times
import std/unittest

import ../src/procrun

proc writeExec(path, body: string) =
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc freshDir(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

suite "procrun concurrent drain, cap, deadline":

  test "flooding stdout and stderr concurrently completes, capped per stream":
    let dir = freshDir("waku-procrun-flood")
    let scriptPath = dir / "floodboth"
    writeExec(scriptPath, """#!/bin/sh
head -c 2000000 /dev/zero >&2 &
head -c 2000000 /dev/zero
wait
exit 0
""")
    let started = epochTime()
    let res = runProc(@[scriptPath], timeoutMs = 30_000,
      maxOutputBytes = 8192)
    let elapsed = epochTime() - started
    assert not res.timedOut, "flooded child was killed, not drained"
    assert res.code == 0
    assert res.stdout.len == 8192
    assert res.stderr.len == 8192
    assert res.stdoutTruncated
    assert res.stderrTruncated
    assert res.stdoutTotal >= 2_000_000
    assert res.stderrTotal >= 2_000_000
    assert elapsed < 20.0, "flood took " & $elapsed & "s"
    removeDir(dir)

  test "a child that never exits is killed at the deadline and reaped":
    let dir = freshDir("waku-procrun-hang")
    let scriptPath = dir / "hang"
    writeExec(scriptPath, "#!/bin/sh\nprintf 'ready\\n'\nsleep 30\n")
    let started = epochTime()
    let res = runProc(@[scriptPath], timeoutMs = 500)
    let elapsed = epochTime() - started
    assert res.timedOut
    assert res.code == 124
    assert "ready" in res.stdout
    assert res.pid > 0
    when defined(linux):
      assert not dirExists("/proc/" & $res.pid), "killed child was not reaped"
    assert elapsed < 6.0, "deadline kill took " & $elapsed & "s"
    removeDir(dir)

  test "feeding stdin while the child floods stdout does not deadlock":
    let dir = freshDir("waku-procrun-stdin-flood")
    let scriptPath = dir / "floodthenread"
    writeExec(scriptPath, """#!/bin/sh
head -c 1000000 /dev/zero
cat >/dev/null
echo AFTER-STDIN
exit 0
""")
    let started = epochTime()
    let res = runProc(@[scriptPath], stdinText = repeat("x", 1_000_000),
      timeoutMs = 30_000, maxOutputBytes = 2_000_000)
    let elapsed = epochTime() - started
    assert not res.timedOut, "child was killed, not drained"
    assert res.code == 0
    assert "AFTER-STDIN" in res.stdout
    assert elapsed < 15.0, "flood took " & $elapsed & "s"
    removeDir(dir)

  test "an exited child whose grandchild keeps writing cannot stall the drain":
    let dir = freshDir("waku-procrun-grandchild")
    let scriptPath = dir / "chattyparent"
    writeExec(scriptPath, "#!/bin/sh\nyes x &\nprintf 'parent done\\n'\nexit 0\n")
    let started = epochTime()
    let res = runProc(@[scriptPath], timeoutMs = 10_000,
      maxOutputBytes = 8192)
    let elapsed = epochTime() - started
    assert not res.timedOut
    assert res.code == 0
    assert elapsed < 8.0, "post-exit drain stalled: " & $elapsed & "s"
    removeDir(dir)

  test "keepTail retains the end of a long stream and counts what was cut":
    let dir = freshDir("waku-procrun-tail")
    let scriptPath = dir / "tail"
    writeExec(scriptPath, """#!/bin/sh
head -c 200000 /dev/zero
echo LAST-LINE
exit 0
""")
    let res = runProc(@[scriptPath], timeoutMs = 30_000,
      maxOutputBytes = 1024, keepTail = true)
    assert res.code == 0
    assert res.stdout.len == 1024
    assert res.stdoutTruncated
    assert res.stdoutTotal > 1024
    assert res.stdout.strip().endsWith("LAST-LINE"),
      "tail end was: " & res.stdout[^16 .. ^1].escape()
    removeDir(dir)

  test "small stdin reaches the child and EOF follows it":
    let res = runProc(@["cat"], stdinText = "hello\n", timeoutMs = 10_000)
    assert not res.timedOut
    assert res.code == 0
    assert res.stdout == "hello\n"
    assert res.stderr == ""

  test "merged stderr lands on the stdout stream":
    let res = runProc(@["sh", "-c", "printf out1; printf err1 >&2"],
      timeoutMs = 10_000, mergeStderr = true)
    assert res.code == 0
    assert "out1" in res.stdout
    assert "err1" in res.stdout
    assert res.stderr == ""

  test "a missing binary is spawn failure 127, never a timeout":
    let res = runProc(@["/nonexistent/waku-no-such-binary"],
      timeoutMs = 10_000)
    assert not res.timedOut
    assert res.code == 127
    assert res.spawnError.len > 0
    assert res.pid == 0

  test "empty argv is spawn failure 127":
    let res = runProc(@[], timeoutMs = 10_000)
    assert res.code == 127
    assert res.spawnError.len > 0
