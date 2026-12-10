## Supervisor — lot 1 T1.2: spawn one worker, supervise, fail open.
##
## Reuses the `tools.runProcess` deadline pattern (sleep 50ms, kill on
## deadline, `timedOut`, exit 124 on kill, 127 when the binary is
## missing) but carries the task on stdin, because a worker reads one
## task line and emits child lines on stdout (see `delegation.nim`).
## Tests inject `WorkerRunner`; the binary passes `defaultWorkerRunner`
## for the live path. No network, no waiting in tests.

import std/json
import std/monotimes
import std/os
import std/osproc
import std/streams
import std/strtabs
import std/strutils
import std/times

import ./a2a
import ./delegation
import ./tools

type
  WorkerRunner* = proc(argv: seq[string], stdinText: string,
      timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.}
    ## Run one worker to completion. Tests inject recordings; live
    ## code passes `defaultWorkerRunner`. The `pid` is the observed
    ## child pid (0 when unknown): the parent stamps it on receipt.

  WorkerOutcome* = object
    timedOut*: bool
    exitCode*: int
    childLines*: seq[JsonNode]
    malformed*: int
    shouldFailOpen*: bool
    error*: string
    pid*: int

  A2aPathFn* = proc(): string {.closure.}
    ## Mint the AF_UNIX socket path for one spawn: tests inject a
    ## recording, live code passes `mintA2aSocketPath`.
  A2aUnixExchangeFn* = proc(path, token, body: string, timeoutMs: int):
      tuple[ok: bool, lines: seq[JsonNode], err: string] {.closure.}
    ## One A2A request/response over a Unix socket: tests inject a
    ## recording, live code passes `a2aExchangeUnix`.

proc collectChildLines*(output: string): tuple[lines: seq[JsonNode],
    malformed: int] =
  ## Split stdout into lines, keep valid child lines, count the rest.
  ## Blank lines are ignored (never malformed); bad JSON or a failed
  ## `parseChildLine` counts once each.
  var lines: seq[JsonNode] = @[]
  var bad = 0
  for raw in output.splitLines():
    let line = raw.strip()
    if line.len == 0:
      continue
    var node: JsonNode
    try:
      node = parseJson(line)
    except JsonParsingError:
      inc bad
      continue
    var err = ""
    if parseChildLine(node, err):
      lines.add(node)
    else:
      inc bad
  (lines: lines, malformed: bad)

proc spawnWorker(argv: seq[string], env: StringTableRef = nil):
    tuple[p: Process, pid: int, err: string] =
  ## Start one worker process. `err` is set (and `p` nil) when it
  ## cannot start, which the callers answer as exit 127.
  if argv.len == 0:
    return (p: nil, pid: 0, err: "no command")
  try:
    let child = startProcess(argv[0], args = argv[1 .. ^1], env = env,
      options = {poUsePath})
    (p: child, pid: child.processID, err: "")
  except OSError as exc:
    (p: nil, pid: 0, err: exc.msg)

proc writeWorkerInput(p: Process, stdinText: string) =
  ## The task line, then EOF: a worker that kept reading would hang on
  ## a parent that already went away.
  try:
    write(p.inputStream, stdinText & "\n")
    flush(p.inputStream)
    close(p.inputStream)
  except OSError, IOError:
    discard

proc waitWorker(p: Process,
    timeoutSec: int): tuple[timedOut: bool, code: int] =
  ## Wait to the deadline, kill past it (exit 124, like `runProcess`).
  let deadline = getMonoTime() + initDuration(seconds = max(0, timeoutSec))
  while p.running and getMonoTime() < deadline:
    sleep(50)
  if p.running:
    try:
      p.kill()
    except OSError:
      discard
    # Reap before returning: a killed child that is never waited on
    # stays a zombie under the parent (live 2026-12-10: the timed-out
    # brief worker sat defunct under the dashboard), and the caller's
    # pipe drain below only terminates once the child is gone.
    try:
      discard p.waitForExit()
    except OSError:
      discard
    return (timedOut: true, code: 124)
  (timedOut: false, code: p.waitForExit())

proc readWorkerOutput(p: Process): tuple[stdout, stderr: string] =
  ## Drain both pipes after the process is done (or killed) and close it.
  try:
    result.stdout = readAll(p.outputStream)
  except OSError, IOError:
    discard
  try:
    result.stderr = readAll(p.errorStream)
  except OSError, IOError:
    discard
  p.close()

proc stdioWorkerRunner*(argv: seq[string], stdinText: string,
    timeoutSec: int): tuple[res: ProcResult, pid: int] =
  ## Phase 1: write the task line, wait to `timeoutSec`, kill past the
  ## deadline. Mirrors `tools.runProcess` outcomes. The `pid` is the
  ## observed child pid via `processID`, 0 when the child never started.
  let started = spawnWorker(argv)
  if started.p.isNil:
    return (res: ProcResult(timedOut: false, code: 127, stdout: "",
      stderr: started.err), pid: 0)
  writeWorkerInput(started.p, stdinText)
  let waited = waitWorker(started.p, timeoutSec)
  let output = readWorkerOutput(started.p)
  (res: ProcResult(timedOut: waited.timedOut, code: waited.code,
    stdout: output.stdout, stderr: output.stderr), pid: started.pid)

proc isGraphBuilderSpawn(argv: seq[string]): bool =
  ## Phase 2 is for the graph-builder clone only: the other worker
  ## roles never serve the loopback surface.
  for arg in argv:
    if arg.startsWith(graphBuilderAgentPrefix):
      return true
  false

proc makeA2aWorkerRunner*(exchange: A2aExchangeFn = nil,
    reservePort: A2aPortFn = nil, mintToken: A2aTokenFn = nil,
    fallback: WorkerRunner = nil, mintPath: A2aPathFn = nil,
    unixExchange: A2aUnixExchangeFn = nil): WorkerRunner =
  ## T6: the parent half of the phase-2 surface. `WAKU_A2A_HTTP` plus a
  ## graph-builder spawn is the only case that tries loopback HTTP;
  ## every other spawn and every failure keeps `fallback` byte for byte.
  ## The parcel is always written on stdin too, so the child's own
  ## bind-failure fallback still runs the turn over stdio.
  ## T3: `WAKU_A2A_UNIX` on top of that gate (POSIX builds only)
  ## selects the Unix-socket transport instead: mint a private-dir
  ## path, hand path + token to the child, drive `a2aExchangeUnix`,
  ## and clean the minted dir up on every exit. Off, the TCP flow
  ## below is byte for byte the T6 one.
  let ex = if exchange.isNil: a2aExchange else: exchange
  let reserve = if reservePort.isNil: reserveLoopbackPort else: reservePort
  let mint = if mintToken.isNil: mintA2aToken else: mintToken
  let stdioFn = if fallback.isNil: stdioWorkerRunner else: fallback
  let mintSockPath = if mintPath.isNil: mintA2aSocketPath else: mintPath
  let unixEx = if unixExchange.isNil: a2aExchangeUnix else: unixExchange
  result = proc(argv: seq[string], stdinText: string,
      timeoutSec: int): tuple[res: ProcResult, pid: int] {.closure.} =
    if not a2aHttpOn(getEnv(a2aHttpEnv)) or not isGraphBuilderSpawn(argv):
      return stdioFn(argv, stdinText, timeoutSec)
    var useUnix = false
    when defined(posix):
      useUnix = a2aHttpOn(getEnv(a2aUnixEnv))
    var port = 0
    var sockPath = ""
    var token = ""
    # Cleanup defer registered here, at proc scope, not inside the
    # mint branch below: a defer ends with its enclosing block, so
    # one inside the `if useUnix` branch would fire before the child
    # even spawns. Guarded on the minted path, it is a no-op until a
    # Unix mint fills `sockPath`, then it runs on every exit.
    defer:
      if sockPath.len > 0:
        removeMintedA2aSocket(sockPath)
    if useUnix:
      try:
        token = mint()
        sockPath = mintSockPath()
      except OSError, ValueError:
        # No entropy, no private dir, or a minted path past the
        # sockaddr_un limit: the stdio turn is still a valid answer.
        return stdioFn(argv, stdinText, timeoutSec)
      if token.len == 0 or sockPath.len == 0:
        return stdioFn(argv, stdinText, timeoutSec)
    else:
      try:
        port = reserve()
        token = mint()
      except OSError:
        # No entropy or no port: the stdio turn is still a valid answer.
        return stdioFn(argv, stdinText, timeoutSec)
      if port <= 0 or token.len == 0:
        return stdioFn(argv, stdinText, timeoutSec)
    var childEnv = newStringTable(modeCaseSensitive)
    for key, value in envPairs():
      childEnv[key] = value
    childEnv[a2aHttpEnv] = "1"
    # The counterpart transport key is cleared either way: the child
    # env copies the parent's, and a stray WAKU_A2A_SOCK (TCP mode)
    # or WAKU_A2A_PORT (unix mode) must never flip the child's
    # transport away from the one this runner is driving.
    if useUnix:
      childEnv[a2aSockEnv] = sockPath
      childEnv[a2aPortEnv] = ""
    else:
      childEnv[a2aPortEnv] = $port
      childEnv[a2aSockEnv] = ""
    childEnv[a2aTokenEnv] = token
    childEnv[a2aDeadlineEnv] = $max(1000, timeoutSec * 1000 - 2000)
    let started = spawnWorker(argv, childEnv)
    if started.p.isNil:
      return (res: ProcResult(timedOut: false, code: 127, stdout: "",
        stderr: started.err), pid: 0)
    let totalSec = max(1, timeoutSec)
    let startedAt = getMonoTime()
    writeWorkerInput(started.p, stdinText)
    var answer: tuple[ok: bool, lines: seq[JsonNode], err: string]
    try:
      if useUnix:
        answer = unixEx(sockPath, token, a2aRequestBody(stdinText),
          totalSec * 1000)
      else:
        answer = ex(port, token, a2aRequestBody(stdinText), totalSec * 1000)
    except OSError:
      # A socket that cannot even be created (fd exhaustion) must land
      # on the same stdio fallback as a refused exchange, never raise
      # out of the runner. The err text is fixed: nothing peer-chosen.
      answer = (ok: false, lines: @[], err: "a2a socket failed")
    if answer.ok:
      # The child exits right after answering; a short grace covers it.
      discard waitWorker(started.p, 5)
      let output = readWorkerOutput(started.p)
      var stdoutText = ""
      for line in answer.lines:
        stdoutText.add($line & "\n")
      return (res: ProcResult(timedOut: false, code: 0,
        stdout: stdoutText, stderr: output.stderr), pid: started.pid)
    # The exchange did not answer: the child may have failed to bind and
    # run the stdio turn, so wait what is left of the budget and read it.
    let elapsed = (getMonoTime() - startedAt).inSeconds.int
    let waited = waitWorker(started.p, max(1, totalSec - elapsed))
    let output = readWorkerOutput(started.p)
    if output.stdout.strip().len > 0:
      # Fixed marker only: `answer.err` may carry peer-chosen text and
      # is never echoed onto the child's stderr.
      var errText = output.stderr
      if errText.len > 0 and not errText.endsWith("\n"):
        errText.add("\n")
      errText.add("a2a fallback to stdio\n")
      return (res: ProcResult(timedOut: waited.timedOut, code: waited.code,
        stdout: output.stdout, stderr: errText), pid: started.pid)
    (res: ProcResult(timedOut: waited.timedOut, code: waited.code,
      stdout: output.stdout, stderr: "a2a exchange failed: " & answer.err),
      pid: started.pid)

proc defaultWorkerRunner*(argv: seq[string], stdinText: string,
    timeoutSec: int): tuple[res: ProcResult, pid: int] =
  ## Live path. With `WAKU_A2A_HTTP` off this is phase 1 byte for byte;
  ## on, a graph-builder spawn first tries the phase-2 loopback
  ## exchange and falls back to the stdio turn the parcel was written
  ## for either way.
  let runner = makeA2aWorkerRunner()
  runner(argv, stdinText, timeoutSec)

proc runWorker*(argv: seq[string], task: JsonNode, timeoutSec: int,
    runner: WorkerRunner): WorkerOutcome =
  ## Supervise one worker turn. Fails open (caller runs the local
  ## loop) when the deadline fires, the exit is non-zero, or no valid
  ## child line arrived. The observed `pid` stamps every child line
  ## when non-zero (parent truth wins); zero keeps the child value.
  let run = runner(argv, $task, timeoutSec)
  let res = run.res
  let observedPid = run.pid
  var collected = collectChildLines(res.stdout)
  if observedPid != 0:
    for line in collected.lines.mitems:
      if line.kind == JObject:
        line["pid"] = %observedPid
  let failOpen = res.timedOut or res.code != 0 or
    collected.lines.len == 0
  var err = ""
  if res.timedOut:
    err = "worker timed out"
  elif res.code != 0:
    err = "worker exit code " & $res.code
  elif collected.lines.len == 0:
    err = "no valid child lines"
  WorkerOutcome(timedOut: res.timedOut, exitCode: res.code,
    childLines: collected.lines, malformed: collected.malformed,
    shouldFailOpen: failOpen, error: err, pid: observedPid)
