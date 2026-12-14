# Package metadata for the Waku Nim port.
# `nimble install --depsOnly` is the only step that touches the network
# (it fetches `db_connector` and `mimalloc_nim`); `nimble build` and
# `nimble test` make no network calls once the dependencies are installed.
# `db_connector` is the stdlib db_sqlite successor (same API, links the
# system SQLite) and ships phase 1+. `mimalloc_nim` is mandatory: it
# optimizes dynamic memory usage, activated at compile time with
# `-d:useMimalloc` (plus `import mimalloc/config` in the .nims file).

version       = "0.0.1"
# The one editable copy of the version number. `src/waku.nim` reads this line
# at compile time (`staticRead("../waku.nimble")`), so `waku --version` and
# nimble cannot disagree. The literal stays here because nimble reads this
# file where `src/` is not beside it (an installed package keeps its sources
# at the package root) and refreshes what it read only when this file changes.
# Shape: `\d+\.\d+\.\d+`, pinned by `tests/test_version.nim`.
author        = "Waku contributors"
description   = "Local-first personal assistant: Nim port skeleton (phase 0)"
license       = "MIT"
srcDir        = "src"
bin           = @["waku"]

requires "nim >= 2.0.0"
requires "db_connector >= 0.1.0"
requires "https://github.com/jdelgadoalfonso/mimalloc_nim.git#main"

# The offline suite, written down instead of discovered. `nimble test` finds
# `tests/` on its own, so nothing about what RUNS changes here: the point is
# that the manifest a reader opens states the contract instead of leaving it to
# an auto-discovery nobody can see. Three consequences are now explicit rather
# than lucky:
#
# - A new suite is picked up by naming it `tests/test_*.nim`. That is the whole
#   convention, and the empty case below refuses instead of reporting a green
#   run that tested nothing.
# - Sorted, so the suite that reports a failure first is the same one on every
#   machine — `listFiles` returns whatever the filesystem hands back.
# - The first failure stops the run, so a suite that failed and a suite that
#   never ran cannot both look like a pass.
#
# Compilation is the slow part (measured: ~90% of the wall time; the biggest
# suite, `test_dashboard`, compiles for ~23s and runs for ~5s), so the task
# works in two phases. `--parallelBuild:on` does not help (measured) and is
# not used.
#
# 1. Compile every suite with `nim c` (no `-r`), in parallel, at most
#    one batch of `jobs` (= the processor count, capped at the suite
#    count) at a time, every compile sharing the one default nimcache.
#    Each compile's output goes to a per-suite temp file, so a dozen
#    compilers never interleave on the terminal, and one short line
#    reports each suite as its batch job is waited on. (Batches, not a
#    rolling pool: nimble tasks run as NimScript, and `std/osproc`
#    cannot be imported there — its module needs system procs the
#    NimScript subset lacks, measured as `undeclared identifier:
#    'alloc0'` on Nim 2.4.3 / nimble 0.28.1 — so the pool is shell
#    background jobs, and `wait` collects each job's exit status into a
#    temp failures file.) A cold shared nimcache races at link time —
#    concurrent writers of the same cache objects (measured: 4 of 8
#    parallel compiles failed cold, 8 of 8 clean warm) — so a phase-1
#    failure does not abort the task: those suites are recompiled one by
#    one in the retry step, with the compiler's output shown. A suite
#    that still will not compile is named and the task quits before
#    anything has run.
# 2. Run the compiled binaries, sequentially, in the sorted order above,
#    stopping at the first failure — the old `nim c -r` loop's semantics,
#    unchanged. `nim c tests/test_x.nim` writes `tests/test_x`, so phase 2
#    executes `./tests/test_x`.
#
# Every suite compiles and runs with `nim/` as the working directory,
# because pins read the checkout relative to it (`tests/test_cli.nim` walks
# up to `data/providers.toml`). `nim c -r` inherited this task's directory,
# and both phases do too, so the pins see the same tree they see when a
# human types the command.
import std/algorithm # `sort` below.
import std/strutils # `join`, `parseInt`, `replace` and `splitLines` below.
# Top level: a task body cannot import.

proc shellQuote(s: string): string =
  ## One POSIX single-quoted shell word (OCR BUILD): suite names and
  ## temp paths reach `exec`/shell strings in the test task, and a
  ## name carrying spaces or shell metacharacters must arrive as one
  ## literal argument, never as syntax. Single quotes are escaped
  ## the POSIX way (`'\''`).
  "'" & s.replace("'", "'\\''") & "'"

task test, "Compiles and runs every tests/test_*.nim suite (offline, no key)":
  var suites: seq[string] = @[]
  for suite in listFiles("tests"):
    if suite.startsWith("test") and suite.endsWith(".nim"):
      suites.add(suite)
  suites.sort()
  if suites.len == 0:
    quit("no suites in tests/ — name them tests/test_*.nim")

  # Delete every suite's stale binary BEFORE phase 1 (OCR BUILD): a
  # compile failure recorded nowhere must never let phase 2 execute
  # last run's binary and report a false green.
  for suite in suites:
    let binPath = suite[0 ..< suite.len - 4]
    if fileExists(binPath):
      rmFile(binPath)

  # Phase 1: compile everything, in parallel batches, each compile's
  # output captured in its own temp file instead of interleaving on the
  # terminal. `std/osproc` cannot be imported from a nimble task (see
  # the header comment), so the pool is one shell command per batch:
  # background jobs `p0`, `p1`, ... whose exit statuses `wait` collects,
  # appending failures to a temp file the task reads back afterwards.
  var jobs = min(4, suites.len)
  try:
    let n = parseInt(gorge("nproc").strip())
    if n > 0:
      jobs = min(n, suites.len)
  except Exception:
    try:
      let n = parseInt(gorge("sysctl -n hw.ncpu").strip())
      if n > 0:
        jobs = min(n, suites.len)
    except Exception:
      discard
  echo "Phase 1: compiling ", suites.len, " suites in parallel (jobs=",
    jobs, ") ..."
  # A private per-run temp dir (OCR BUILD): fixed names under the
  # shared TMPDIR let concurrent runs — or another local user via a
  # planted symlink — truncate/forge the failure record. `mktemp -d`
  # creates a 0700 directory only this run can write.
  let runDir = gorge("mktemp -d").strip()
  if runDir.len == 0:
    quit("mktemp -d failed: cannot create a private per-run test dir")
  let failFile = runDir & "/failures.txt"
  var logs: seq[string] = @[]
  for i in 0 ..< suites.len:
    logs.add(runDir & "/compile-" & $i & ".log")
  var idx = 0
  while idx < suites.len:
    let batchEnd = min(idx + jobs, suites.len)
    var cmd = ""
    for s in idx ..< batchEnd:
      cmd &= "nim c --hints:off " & shellQuote(suites[s]) & " >" &
        shellQuote(logs[s]) & " 2>&1 & p" & $(s - idx) & "=$!; "
    for s in idx ..< batchEnd:
      let progress = "(" & $(s + 1) & "/" & $suites.len & ")"
      cmd &= "if wait $p" & $(s - idx) & "; then echo " &
        shellQuote("Compiled " & suites[s] & " " & progress) &
        "; rm -f " & shellQuote(logs[s]) &
        "; else echo " &
        shellQuote("Compile failed, will retry: " & suites[s] & " " &
          progress) &
        "; echo " & shellQuote(suites[s]) & " >> " &
        shellQuote(failFile) & "; fi; "
    exec cmd
    idx = batchEnd
  # Read the failure record with `readFile`, not `gorge cat` (OCR
  # BUILD): gorge discards the exit status, so a lost record read as
  # "nothing failed". A record that cannot be read aborts the run,
  # and names matching no suite abort it too — the record is data
  # to validate, never shell input.
  var failed: seq[string] = @[]
  if fileExists(failFile):
    var record = ""
    try:
      record = readFile(failFile)
    except Exception:
      quit("cannot read phase-1 failure record: refusing a " &
        "possibly false-green run")
    for line in record.splitLines():
      if line.len > 0:
        if line notin suites:
          quit("phase-1 failure record names an unknown suite '" &
            line & "': refusing to run it")
        failed.add(line)
    rmFile(failFile)

  # The cold-nimcache races from phase 1, if any, get a sequential retry
  # with the compiler's output on the terminal. A suite that still fails
  # is broken, not racy: name it and stop before running anything.
  var stillFailed: seq[string] = @[]
  for suite in failed:
    echo "Retrying sequentially: ", suite
    try:
      exec "nim c --hints:off " & shellQuote(suite)
    except OSError:
      stillFailed.add(suite)
  for log in logs:
    if fileExists(log):
      rmFile(log)
  if stillFailed.len > 0:
    try:
      rmDir(runDir)
    except Exception:
      discard
    quit("compilation failed for: " & stillFailed.join(", "))

  # Every suite's binary must exist before phase 2 runs any of them
  # (OCR BUILD): produced by THIS run's phase 1 — the stale ones
  # were deleted above — or the run stops here, named.
  for suite in suites:
    let binPath = suite[0 ..< suite.len - 4]
    if not fileExists(binPath):
      quit("phase 1 produced no binary for " & suite &
        ": refusing to run")

  # Phase 2: run, sequentially in sorted order, stopping at the first
  # failure, as the old `nim c -r` loop did (`exec` raises on a nonzero
  # exit, which is what stops the loop). The slice strips the `.nim`:
  # `nim c tests/test_x.nim` writes `tests/test_x`.
  for suite in suites:
    echo "Running ", suite
    exec shellQuote("./" & suite[0 ..< suite.len - 4])
  try:
    rmDir(runDir)
  except Exception:
    discard

# The live-TLS build, and the ONE place its switches are typed.
#
# `-d:ssl` is the compiler's own switch: it links the system libssl and
# is what `std/httpclient`'s no-TLS guard checks, so without it every
# `https://` request raises before it connects. `-d:wakuTls` is this
# port's, and it is what says a developer meant it — it attaches the
# `std/net.SslContext` from `http.nim` to every live client and lets
# `liveDiscordWire` dial `wss://gateway.discord.gg`. Both, or neither:
# one alone degrades to the default build rather than compiling
# something half-encrypted.
#
# No new package (rule 3): `std/net` plus `wrappers/openssl` are stdlib
# and libssl is the system's, so this costs a build switch and an
# OpenSSL development package, not a dependency.
#
# The binary is written as `waku_tls`, NOT over `waku`, so a TLS build
# and a default build can sit in the same tree and the default binary
# is still the one `nimble build` produced.
const tlsDefines* = "-d:ssl -d:wakuTls"

task buildTls, "Compiles the same binary with live TLS (needs the OpenSSL headers)":
  exec "nim c --hints:off " & tlsDefines & " -o:waku_tls src/waku.nim"

task testTls, "Runs tests/test_tls.nim in the live-TLS build (offline, no key)":
  exec "nim c -r --hints:off " & tlsDefines &
    " -o:tests/test_tls_flagged tests/test_tls.nim"

# Optional ANSI styling, and the ONE place its switch is typed.
#
# `-d:wakuStyle` says a developer wants the CLI's optional
# decoration; without it every surface prints plain text. The
# styling code lives in `src/style.nim`, which compiles in both
# builds; only this flag makes it import the vendored
# `terminal_style` and wrap output in SGR controls.
#
# No new package (rule 3): `terminal_style` is vendored under
# `vendor/terminal_style` (MIT, see `vendor/THIRD_PARTY_NOTICES.md`)
# and reached with `--path`, so `requires` and `nimble build` are
# untouched. `NO_COLOR` and `TERM=dumb` disable it at run time.
#
# The binary is written as `waku_style`, NOT over `waku`, for the
# same reason as `waku_tls`: a styled build and a default build
# can sit in the same tree.
const styleDefines* = "-d:wakuStyle"
const stylePath* = "--path:vendor/terminal_style"

task buildStyle, "Compiles the same binary with optional ANSI styling":
  exec "nim c --hints:off " & stylePath & " " & styleDefines &
    " -o:waku_style src/waku.nim"

task testStyle, "Runs the styled renderer pins (offline, no key)":
  exec "nim c -r --hints:off " & stylePath & " " & styleDefines &
    " -o:tests/test_style_flagged tests/test_style.nim"

task envExample, "Checks the generated Connections block in .env.example from data/ (offline, no key; --write rewrites with explicit user request)":
  exec "nim c -r --hints:off env_example.nim -- --check"
