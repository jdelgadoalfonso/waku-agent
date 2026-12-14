## procrun — the one subprocess runner seam (OCR slice 4, PIPE cluster).
##
## Every run-to-completion child in the binary goes through here:
## stdin is fed, stdout and stderr are drained, and the child is
## waited on CONCURRENTLY, in a single select() loop over
## non-blocking pipe fds. The sequential shape this replaces —
## poll for exit, then readAll one stream, then the other — had
## three hang shapes: a child flooding past the ~64 KB pipe buffer
## blocked on write and never exited (reported as a timeout), a
## stdin larger than the pipe blocked its writer before any drain
## started, and a grandchild inheriting a pipe kept a post-exit
## readAll (or a quiet-window drain) alive forever.
##
## Semantics fixed here, once:
## - concurrent drain of stdout/stderr; stdin written without ever
##   blocking a read (interleaved chunks, EOF delivered on completion
##   or when the child goes away);
## - each stream retained up to `maxOutputBytes` (head by default,
##   tail when `keepTail` — the compiler-error shape); the rest is
##   drained and discarded, with totals and truncation flags kept;
## - an overall deadline: past it the child is SIGKILLed
##   (`timedOut`, legacy code 124) and reaped with a bounded wait;
## - after the child exits, at most `postExitDrainBudgetMs` is spent
##   draining what a surviving grandchild holds open — quiet pipes
##   end it sooner, chatty ones cannot extend it;
## - spawn failure is code 127 with `spawnError` set, never a timeout.
##
## Linux/POSIX only, like the rest of the binary (`switch("os",
## "linux")` in config.nims): select/fcntl over pipe fds, the same
## approach skillcompile already used for its single merged stream.

import std/monotimes
import std/os
import std/osproc
import std/posix
import std/strtabs
import std/times

const
  defaultMaxOutputBytes* = 4 * 1024 * 1024
    ## Per-stream retained-bytes default for the delegating runners
    ## (tools.runProcess and its callers). Generous for legit output
    ## (replies, diffs, worker lines — all post-truncated by callers
    ## that care), finite so a flooding child cannot exhaust memory.
  reapGraceMs* = 2_000
    ## How long kill+reap may wait for the killed child to come back
    ## as an exit status before the runner stops waiting. SIGKILL
    ## makes this a formality outside uninterruptible sleep.
  postExitDrainBudgetMs* = 1_000
    ## Absolute ceiling on draining after the child is gone: a
    ## grandchild holding the pipe and writing forever eats this
    ## budget and no more.
  postExitQuietMs* = 100
    ## Draining also ends after this long with no new bytes, so a
    ## quiet grandchild holding the pipe costs a tenth of a second.

  pollSliceMs = 20
  readChunkBytes = 8 * 1024
  stdinChunkBytes = 4096

type
  ProcRunResult* = object
    ## One finished (or killed) run. `code` is the child's exit code,
    ## 124 when `timedOut` (the legacy tools/supervisor convention),
    ## 127 when the child never spawned (`spawnError` then carries
    ## the OS reason and `stderr` mirrors it). `stdoutTotal` counts
    ## every byte drained, retained or not.
    timedOut*: bool
    code*: int
    stdout*: string
    stderr*: string
    pid*: int
    stdoutTruncated*: bool
    stderrTruncated*: bool
    stdoutTotal*: int
    stderrTotal*: int
    spawnError*: string

  Capture = object
    text: string
    total: int
    truncated: bool
    cap: int
    keepTail: bool

  ProcSession* = ref object
    ## A running child plus its drain state. `runProc` drives one to
    ## completion; the supervisor's A2A path drives one around its
    ## socket exchange (feed, wait, drain) instead. Fields stay
    ## private: the procs below are the whole interface.
    p: Process
    pidValue: int
    stdinText: string
    stdinOff: int
    stdinDone: bool
    inFd: cint
    outFd: cint
    errFd: cint
    outEof: bool
    errEof: bool
    outCap: Capture
    errCap: Capture
    merged: bool
    closed: bool

proc cErrnoLocation(): ptr cint {.importc: "__errno_location",
  header: "<errno.h>".}

proc cErrno(): cint =
  ## glibc errno, read right after a raw posix call. The binary
  ## targets linux/glibc (config.nims), and std/os exposes no getter.
  cErrnoLocation()[]

proc addTo(cap: var Capture, chunk: string) =
  cap.total += chunk.len
  if cap.keepTail:
    cap.text.add(chunk)
    if cap.text.len > cap.cap:
      cap.truncated = true
      cap.text = cap.text[^cap.cap .. ^1]
  else:
    if cap.text.len < cap.cap:
      let take = min(chunk.len, cap.cap - cap.text.len)
      cap.text.add(chunk[0 ..< take])
    if cap.total > cap.cap:
      cap.truncated = true

proc setNonBlocking(fd: cint) =
  let flags = posix.fcntl(fd, F_GETFL)
  if flags >= 0:
    discard posix.fcntl(fd, F_SETFL, flags or O_NONBLOCK)

proc finishStdin(s: ProcSession) =
  ## Deliver EOF: close our write end, then park a sacrificial
  ## /dev/null fd on the same number so the Process.close() at
  ## session end can never double-close a reused fd.
  if s.stdinDone:
    return
  s.stdinDone = true
  discard posix.close(s.inFd)
  let dn = posix.open("/dev/null", O_WRONLY)
  if dn >= 0 and dn != s.inFd:
    discard posix.dup2(dn, s.inFd)
    discard posix.close(dn)

proc writeOnce(s: ProcSession) =
  if s.stdinDone:
    return
  if s.stdinOff >= s.stdinText.len:
    finishStdin(s)
    return
  let want = min(stdinChunkBytes, s.stdinText.len - s.stdinOff)
  let got = posix.write(s.inFd,
    addr s.stdinText[s.stdinOff], want)
  if got > 0:
    s.stdinOff += got
    if s.stdinOff >= s.stdinText.len:
      finishStdin(s)
  elif got < 0:
    let err = cErrno()
    if err != EAGAIN and err != EINTR:
      finishStdin(s)  # EPIPE and friends: the child is gone or deaf

proc readOnce(fd: cint, cap: var Capture, eof: var bool) =
  if eof:
    return
  var buffer = newString(readChunkBytes)
  let got = posix.read(fd, addr buffer[0], buffer.len)
  if got > 0:
    cap.addTo(buffer[0 ..< got])
  elif got == 0:
    eof = true
  else:
    let err = cErrno()
    if err != EAGAIN and err != EINTR:
      eof = true

proc childExitCode(p: Process): int =
  ## Exit code, or -1 while running (or when the wait itself fails —
  ## every caller bounds its loop by a deadline, never by this proc).
  try:
    result = p.peekExitCode()
  except OSError:
    result = -1

proc reapBounded(p: Process, graceMs: int): int =
  ## Poll for the exit status up to `graceMs`; -1 if still running.
  let deadline = getMonoTime() + initDuration(milliseconds = graceMs)
  while true:
    let code = childExitCode(p)
    if code != -1 or getMonoTime() >= deadline:
      return code
    sleep(10)

proc killAndReap(p: Process): int =
  try:
    p.kill()
  except OSError:
    discard
  reapBounded(p, reapGraceMs)

proc closeSession(s: ProcSession) =
  if s.closed:
    return
  s.closed = true
  try:
    s.p.close()
  except OSError, IOError:
    discard

proc remainingMs(deadline: MonoTime): int =
  max(0, (deadline - getMonoTime()).inMilliseconds.int)

proc pumpSession(s: ProcSession, waitMs: int) =
  ## One select() round: wait up to `waitMs` for any pipe to move,
  ## then service each ready fd once (one chunk). Reads and the
  ## stdin write interleave here, which is the whole point.
  if s.closed:
    return
  var readSet, writeSet: TFdSet
  FD_ZERO(readSet)
  FD_ZERO(writeSet)
  var maxFd = 0'i32
  if not s.outEof:
    FD_SET(s.outFd, readSet)
    maxFd = max(maxFd, s.outFd)
  if not s.merged and not s.errEof:
    FD_SET(s.errFd, readSet)
    maxFd = max(maxFd, s.errFd)
  if not s.stdinDone:
    FD_SET(s.inFd, writeSet)
    maxFd = max(maxFd, s.inFd)
  if maxFd == 0:
    sleep(waitMs)
    return
  var timeout = Timeval(tv_sec: posix.Time(waitMs div 1000),
                        tv_usec: Suseconds((waitMs mod 1000) * 1000))
  let ready = select(maxFd + 1, addr readSet, addr writeSet, nil,
    addr timeout)
  if ready <= 0:
    return
  if not s.outEof and FD_ISSET(s.outFd, readSet) != 0:
    readOnce(s.outFd, s.outCap, s.outEof)
  if not s.merged and not s.errEof and
      FD_ISSET(s.errFd, readSet) != 0:
    readOnce(s.errFd, s.errCap, s.errEof)
  if not s.stdinDone and FD_ISSET(s.inFd, writeSet) != 0:
    writeOnce(s)

proc postExitDrain(s: ProcSession) =
  ## After the child is gone (or killed): read what it already wrote.
  ## Ends at EOF on both streams, at the first quiet window, or when
  ## the absolute budget is spent — in that order of hope. A
  ## chatty grandchild resets the quiet window forever; the budget
  ## is what stops it.
  let start = getMonoTime()
  var lastProgress = start
  let budgetEnd = start + initDuration(milliseconds = postExitDrainBudgetMs)
  let quietEnd = initDuration(milliseconds = postExitQuietMs)
  while true:
    if s.outEof and (s.merged or s.errEof):
      break
    let now = getMonoTime()
    if now >= budgetEnd or now - lastProgress >= quietEnd:
      break
    let before = s.outCap.total + s.errCap.total
    pumpSession(s, min(pollSliceMs,
      min(remainingMs(budgetEnd), postExitQuietMs)))
    if s.outCap.total + s.errCap.total != before:
      lastProgress = getMonoTime()

proc resultOf(s: ProcSession, timedOut: bool, code: int): ProcRunResult =
  result.timedOut = timedOut
  result.code = code
  result.stdout = s.outCap.text
  result.pid = s.pidValue
  result.stdoutTruncated = s.outCap.truncated
  result.stdoutTotal = s.outCap.total
  if not s.merged:
    result.stderr = s.errCap.text
    result.stderrTruncated = s.errCap.truncated
    result.stderrTotal = s.errCap.total

proc startProcSession*(argv: seq[string], stdinText = "",
    workdir = "", env: StringTableRef = nil,
    maxOutputBytes = defaultMaxOutputBytes,
    mergeStderr = false, keepTail = false):
    tuple[session: ProcSession, err: string] =
  ## Spawn one child wired for concurrent draining. `session` is nil
  ## (and `err` set) when the child cannot start. Stdin is fed by
  ## the driving procs below; an empty `stdinText` closes it at once
  ## so readers see EOF, like DEVNULL.
  if argv.len == 0:
    return (session: nil, err: "no command")
  var options = {poUsePath}
  if mergeStderr:
    options.incl(poStdErrToStdOut)
  var child: Process
  try:
    child = startProcess(argv[0], workingDir = workdir,
      args = argv[1 .. ^1], env = env, options = options)
  except OSError as exc:
    return (session: nil, err: exc.msg)
  let cap = if maxOutputBytes > 0: maxOutputBytes
            else: defaultMaxOutputBytes
  result.session = ProcSession(p: child, pidValue: child.processID,
    stdinText: stdinText, inFd: cint(child.inputHandle()),
    outFd: cint(child.outputHandle()),
    errFd: cint(child.errorHandle()), merged: mergeStderr,
    outCap: Capture(cap: cap, keepTail: keepTail),
    errCap: Capture(cap: cap, keepTail: keepTail))
  setNonBlocking(result.session.inFd)
  setNonBlocking(result.session.outFd)
  if not mergeStderr:
    setNonBlocking(result.session.errFd)
  if stdinText.len == 0:
    finishStdin(result.session)

proc sessionPid*(s: ProcSession): int =
  ## The observed child pid (0 for a nil session).
  if s.isNil: 0 else: s.pidValue

proc feedSession*(s: ProcSession, timeoutMs: int): bool =
  ## Write the whole stdin parcel, draining outputs meanwhile.
  ## False when the budget ran out or the child exited first; the
  ## rest of the parcel is then simply never delivered (the caller
  ## is already on a failure path).
  let deadline = getMonoTime() +
    initDuration(milliseconds = max(0, timeoutMs))
  while not s.stdinDone:
    if childExitCode(s.p) != -1:
      return false
    if getMonoTime() >= deadline:
      return false
    pumpSession(s, min(pollSliceMs, remainingMs(deadline)))
  true

proc sessionWait*(s: ProcSession,
    timeoutMs: int): tuple[timedOut: bool, code: int] =
  ## Wait to the deadline while draining, kill past it (code 124,
  ## reap bounded) — the supervisor's waitWorker, with the drain
  ## folded in instead of bolted on after. Does not close: the
  ## caller takes the output via `sessionDrainAndClose`.
  let deadline = getMonoTime() +
    initDuration(milliseconds = max(0, timeoutMs))
  while true:
    let code = childExitCode(s.p)
    if code != -1:
      return (timedOut: false, code: code)
    if getMonoTime() >= deadline:
      discard killAndReap(s.p)
      return (timedOut: true, code: 124)
    pumpSession(s, min(pollSliceMs, remainingMs(deadline)))

proc sessionDrainAndClose*(s: ProcSession):
    tuple[stdout: string, stderr: string] =
  ## Bounded post-exit drain, then close. Backstop: a still-running
  ## child is killed and reaped first, so closing never orphans it.
  if s.isNil:
    return (stdout: "", stderr: "")
  if childExitCode(s.p) == -1:
    discard killAndReap(s.p)
  postExitDrain(s)
  let res = resultOf(s, timedOut = false, code = 0)
  closeSession(s)
  (stdout: res.stdout, stderr: res.stderr)

proc sessionFinish*(s: ProcSession, timeoutMs: int): ProcRunResult =
  ## Run-to-completion: feed, drain, and wait under one deadline;
  ## kill + bounded reap past it; bounded post-exit drain; close.
  let deadline = getMonoTime() +
    initDuration(milliseconds = max(0, timeoutMs))
  var timedOut = false
  var code = -1
  while true:
    code = childExitCode(s.p)
    if code != -1:
      break
    if getMonoTime() >= deadline:
      timedOut = true
      discard killAndReap(s.p)
      code = 124
      break
    pumpSession(s, min(pollSliceMs, remainingMs(deadline)))
  postExitDrain(s)
  result = resultOf(s, timedOut, code)
  closeSession(s)

proc runProc*(argv: seq[string], stdinText = "", workdir = "",
    env: StringTableRef = nil, timeoutMs = 20_000,
    maxOutputBytes = defaultMaxOutputBytes,
    mergeStderr = false, keepTail = false): ProcRunResult =
  ## Spawn, drive to completion under `timeoutMs`, return the exit
  ## code and the capped captured output. See the module header for
  ## the full contract; spawn failure is 127 + `spawnError`.
  let started = startProcSession(argv, stdinText, workdir, env,
    maxOutputBytes, mergeStderr, keepTail)
  if started.session.isNil:
    return ProcRunResult(code: 127, stderr: started.err,
      spawnError: started.err)
  sessionFinish(started.session, timeoutMs)
