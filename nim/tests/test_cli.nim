## Phase 4e tests: CLI dispatch, snapshot, client config errors.
## Offline only: temp homes, scrubbed env, no network (every clientFor
## failure happens before any socket; runCommand paths tested never pass
## config).
##
## Phase 7d2 changed four of those pins: `telegram`, `discord`,
## `whatsapp` and `voice` are real dispatches now, so they refuse
## honestly (exit 1, a credential or a missing build piece) where the
## phase-4e stub printed "not yet implemented" and exited 0. Every pin
## below passes a temp home as `dotenvStart`, which keeps the `.env`
## walk (now part of a gateway dispatch, as in Python's import-time
## `_load_env`) away from the repo checkout.

import std/algorithm
import std/json
import std/os
import std/posix
import std/strutils
import std/syncio
import std/tables
import std/unittest

import db_connector/db_sqlite

import ../src/a2a
import ../src/capability_requests
import ../src/cli
import ../src/client
import ../src/config
import ../src/db
import ../src/delegation
import ../src/gateway
import ../src/github
import ../src/integrations
import ../src/mcp
import ../src/memory
import ../src/providers
import ../src/waku
import ../src/worker_gather

const scrubNames = ["WAKU_PROVIDER", "WAKU_API_KEY", "WAKU_MODEL",
  "WAKU_SMALL_MODEL", "WAKU_BASE_URL", "WAKU_HOME", "WAKU_MAX_ITERATIONS",
  "WAKU_MAX_TOKENS", "WAKU_HISTORY_TURNS",
  "ANTHROPIC_API_KEY"]

proc scrubEnv(extra: openArray[string] = []): seq[(string, string, bool)] =
  ## Every var the test pins against, gone for the duration of the test.
  ## `extra` carries the per-suite names (a gateway token lives outside
  ## the `WAKU_*` list) with the same save/restore contract.
  for n in scrubNames:
    result.add((n, getEnv(n), existsEnv(n)))
    delEnv(n)
  for n in extra:
    result.add((n, getEnv(n), existsEnv(n)))
    delEnv(n)

proc restoreEnv(saved: seq[(string, string, bool)]) =
  for (n, v, was) in saved:
    if was: putEnv(n, v)
    else: delEnv(n)

proc freshHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc registryPath(): string =
  ## The real `data/providers.toml` from the repo checkout layout.
  result = parentDir(getCurrentDir()) / "data" / "providers.toml"

proc anthropicKeyEnv(): string =
  for p in loadProviders(registryPath()):
    if p.name == "anthropic":
      return p.keyEnv
  raise newException(ValueError, "no anthropic row in providers.toml")

suite "phase 4e memory snapshot":
  test "empty memory renders counts and nones":
    let home = freshHome("waku-cli-empty")
    let db = connectDb(home)
    let snap = memorySnapshot(db)
    assert "Semantic facts (0)" in snap
    assert "Recent episodes (0)" in snap
    assert "Unconsolidated chat messages: 0" in snap
    assert snap.count("- none yet") == 2
    db.close()
    removeDir(home)

  test "seeded memory renders rows verbatim":
    let home = freshHome("waku-cli-seed")
    let db = connectDb(home)
    db.addFact("Alex", "likes sailing")
    db.addEpisode("shipped the loop", "2026-09-28 10:00")
    db.logChat("hi", "hello")
    let snap = memorySnapshot(db)
    assert "Semantic facts (1)" in snap
    assert "- [alex] likes sailing" in snap
    assert "Recent episodes (1)" in snap
    assert "- 2026-09-28 10:00 - shipped the loop" in snap
    assert "Unconsolidated chat messages: 2" in snap
    db.close()
    removeDir(home)

suite "phase 4e client config":
  test "unknown provider names the visible ones":
    let saved = scrubEnv()
    var s = defaultSettings()
    s.provider = "nope"
    try:
      discard clientFor(s, loadProviders(registryPath()), "", "")
      assert false, "must raise"
    except ClientConfigError as exc:
      assert "Unknown WAKU_PROVIDER 'nope'" in exc.msg
      assert "anthropic" in exc.msg
    restoreEnv(saved)

  test "no key says what to set":
    let saved = scrubEnv()
    var s = defaultSettings()  # provider anthropic, no keys anywhere
    try:
      discard clientFor(s, loadProviders(registryPath()), "", "")
      assert false, "must raise"
    except ClientConfigError as exc:
      assert "No API key for provider 'anthropic'" in exc.msg
      assert anthropicKeyEnv() in exc.msg
      assert "Other providers: " in exc.msg
      assert "anthropic" in exc.msg  # the full visible list, like Python
    restoreEnv(saved)

  test "a key builds the client and fills default models":
    let saved = scrubEnv()
    putEnv(anthropicKeyEnv(), "sk-ant-test")
    var s = defaultSettings()
    let client = clientFor(s, loadProviders(registryPath()), "", "")
    assert not client.create.isNil  # wired, no socket touched
    assert s.model.len > 0  # row defaults applied via models_for
    assert s.smallModel.len > 0
    restoreEnv(saved)

  test "a hidden row names its variable":
    let saved = scrubEnv()
    delEnv("WAKU_PLATFORM_BASE_URL")
    var s = defaultSettings()
    s.provider = "waku-platform"
    try:
      discard clientFor(s, loadProviders(registryPath()), "", "")
      assert false, "must raise"
    except ClientConfigError as exc:
      assert exc.msg == "'waku-platform' is not configured: set " &
        "WAKU_PLATFORM_BASE_URL to enable it."
    restoreEnv(saved)

  test "a pasted smart quote is called out":
    let saved = scrubEnv()
    putEnv(anthropicKeyEnv(), "sk-ant-\u201C")
    var s = defaultSettings()
    try:
      discard clientFor(s, loadProviders(registryPath()), "", "")
      assert false, "must raise"
    except ClientConfigError as exc:
      assert "non-ASCII character" in exc.msg
    restoreEnv(saved)

suite "phase 4e dispatch":
  test "unknown command prints usage and exits 1":
    assert runCommand(@["bogus"]) == 1

  test "dashboard and connect answer their real dispatches":
    # 7d2 moved telegram/discord/whatsapp/voice into the suite below,
    # `connect` runs its real sign-in dispatch (usage with exit 1 when
    # no door is named, like Python), and `dashboard` validates in
    # process, so it answers 0 without serving a socket.
    assert runCommand(@["dashboard"]) == 0
    assert runCommand(@["connect"]) == 1

  test "chat without keys exits 1 before touching disk or net":
    let saved = scrubEnv()
    let home = freshHome("waku-cli-nokey")
    putEnv("WAKU_HOME", home)
    removeDir(home)  # must stay absent: config must fail first
    assert runCommand(@["chat"], home) == 1
    assert not dirExists(home)
    restoreEnv(saved)
    if dirExists(home):
      removeDir(home)

suite "phase 5d2 connections dispatch":
  test "connections exits 0 on a fresh health store":
    if findProvidersToml().len == 0:
      skip()
    else:
      let saved = scrubEnv()
      let home = freshHome("waku-conn-fresh")
      putEnv("WAKU_HOME", home)
      assert runCommand(@["connections"]) == 0
      restoreEnv(saved)
      removeDir(home)

  test "connections exits 1 when a configured row has stored ERROR":
    if findProvidersToml().len == 0:
      skip()
    else:
      let saved = scrubEnv()
      let tgWasSet = existsEnv("TELEGRAM_BOT_TOKEN")
      let tgValue = getEnv("TELEGRAM_BOT_TOKEN")
      let home = freshHome("waku-conn-error")
      putEnv("WAKU_HOME", home)
      putEnv("TELEGRAM_BOT_TOKEN", "sk-tg-test")
      let store = newHealthStore(home)
      recordHealth(store, "telegram",
        IntegrationStatus(state: error, message: "synthetic outage"))
      assert runCommand(@["connections"]) == 1
      if tgWasSet:
        putEnv("TELEGRAM_BOT_TOKEN", tgValue)
      else:
        delEnv("TELEGRAM_BOT_TOKEN")
      restoreEnv(saved)
      removeDir(home)

## Phase 6b: `mcp` dispatch is real (list/login/logout); every other
## later-phase command stays an honest stub (pin 4e). Offline only:
## tmp homes via `WAKU_HOME`, no subprocess, no socket — the login
## paths exercised here fail before any transport (unknown server,
## oauth-needs-6c), and success paths live in `test_mcp.nim` with
## injected `HttpPostFn` fakes.

## Phase 7d2: `waku telegram|discord|whatsapp|voice` are real dispatches
## now, so the phase-4e "honest stub, exit 0" pin above no longer
## applies to them: each command refuses the way Python's `SystemExit`
## did (a sentence on the terminal, exit 1) or, for voice, the way a
## missing key already made `chat` fail.
##
## Offline only: every pin below stops at a refusal that happens BEFORE
## any socket — an unset credential, the missing TLS build piece, a
## missing provider key — so nothing here reaches Telegram, Discord,
## Meta or an LLM. `dotenvStart` is the temp home, which keeps the `.env`
## walk out of the repo checkout (Python loads it at import time).

suite "phase 7d2 gateway dispatch":
  test "telegram without a token refuses like Python, not like the stub":
    let saved = scrubEnv(["TELEGRAM_BOT_TOKEN"])
    let home = freshHome("waku-cli-tg-notoken")
    putEnv("WAKU_HOME", home)
    assert runCommand(@["telegram"], home) == 1
    restoreEnv(saved)
    removeDir(home)

  test "discord without a token refuses like Python, not like the stub":
    let saved = scrubEnv(["DISCORD_BOT_TOKEN"])
    let home = freshHome("waku-cli-discord-notoken")
    putEnv("WAKU_HOME", home)
    assert runCommand(@["discord"], home) == 1
    restoreEnv(saved)
    removeDir(home)

  test "whatsapp without credentials refuses like Python, not the stub":
    let saved = scrubEnv(["WHATSAPP_TOKEN", "WHATSAPP_PHONE_NUMBER_ID",
      "WHATSAPP_VERIFY_TOKEN", "WHATSAPP_APP_SECRET"])
    let home = freshHome("waku-cli-wa-notoken")
    putEnv("WAKU_HOME", home)
    assert runCommand(@["whatsapp"], home) == 1
    restoreEnv(saved)
    removeDir(home)

  test "voice without keys exits 1 before it opens a recorder":
    let saved = scrubEnv(["WAKU_STT_COMMAND", "WAKU_MIC_COMMAND"])
    let home = freshHome("waku-cli-voice-nokeys")
    putEnv("WAKU_HOME", home)
    assert runCommand(@["voice"], home) == 1
    restoreEnv(saved)
    removeDir(home)

suite "phase 7d2 gateway refusals":
  # The dispatch pins above go through `runCommand` with the default
  # terminal; these inject a logger so the SENTENCE is pinned too, which
  # is the half a person reads. Python raises `SystemExit` with these
  # words, so they are pinned verbatim.

  test "a missing credential is refused with Python's own wording":
    let saved = scrubEnv(["TELEGRAM_BOT_TOKEN", "DISCORD_BOT_TOKEN",
      "WHATSAPP_TOKEN"])
    let home = freshHome("waku-cli-gw-words")
    putEnv("WAKU_HOME", home)
    var log: seq[string] = @[]
    let record: LogFn = proc(line: string) {.closure.} = log.add(line)
    check runTelegramCmd(home, record) == 1
    check log[^1] == "Set TELEGRAM_BOT_TOKEN in .env (message @BotFather " &
      "to create a bot)."
    log.setLen(0)
    check runDiscordCmd(home, record) == 1
    check log[^1] == "Set DISCORD_BOT_TOKEN in .env (create a bot in the " &
      "Discord Developer Portal)."
    log.setLen(0)
    check runWhatsappCmd(home, record) == 1
    check log[^1].startsWith("Set WHATSAPP_TOKEN in .env (Meta Cloud API " &
      "access token).")
    restoreEnv(saved)
    removeDir(home)

  test "whatsapp names the FIRST missing credential, in Python's order":
    let names = ["WHATSAPP_TOKEN", "WHATSAPP_PHONE_NUMBER_ID",
      "WHATSAPP_VERIFY_TOKEN", "WHATSAPP_APP_SECRET"]
    let saved = scrubEnv(names)
    let home = freshHome("waku-cli-wa-order")
    putEnv("WAKU_HOME", home)
    for i in 0 ..< names.len:
      var log: seq[string] = @[]
      let record: LogFn = proc(line: string) {.closure.} = log.add(line)
      for j in 0 ..< i:
        putEnv(names[j], "set")
      check runWhatsappCmd(home, record) == 1
      check log.len == 1   # one line, the gap, then it stops
      check ("Set " & names[i] & " in .env") in log[0]
      for j in 0 ..< i:
        delEnv(names[j])
    restoreEnv(saved)
    removeDir(home)

  test "voice with a key but no engines names the first missing engine":
    # A real agent (a key builds a client and touches no socket) in front
    # of `voiceMain`, which is where Python's `sounddevice` check became
    # the three external commands. The session never opens a mic.
    let saved = scrubEnv(["WAKU_STT_COMMAND", "WAKU_MIC_COMMAND",
      "WAKU_TTS_COMMAND"])
    let home = freshHome("waku-cli-voice-noengines")
    putEnv("WAKU_HOME", home)
    putEnv(anthropicKeyEnv(), "sk-ant-test")
    var log: seq[string] = @[]
    let record: LogFn = proc(line: string) {.closure.} = log.add(line)
    check runVoiceCmd(home, record) == 1
    check log.len == 1
    check "WAKU_STT_COMMAND" in log[0]
    restoreEnv(saved)
    removeDir(home)

suite "phase 6b mcp dispatch":
  test "mcp with no config lists empty with exit 0":
    let saved = scrubEnv()
    let home = freshHome("waku-mcp-cli-empty")
    putEnv("WAKU_HOME", home)
    assert runCommand(@["mcp"]) == 0
    restoreEnv(saved)
    removeDir(home)

  test "mcp logout of an unknown account exits 0":
    let saved = scrubEnv()
    let home = freshHome("waku-mcp-cli-logout")
    putEnv("WAKU_HOME", home)
    assert runCommand(@["mcp", "logout", "ghost"]) == 0
    restoreEnv(saved)
    removeDir(home)

  test "mcp login on unknown and oauth servers exits 1 without transport":
    let saved = scrubEnv()
    let home = freshHome("waku-mcp-cli-login")
    putEnv("WAKU_HOME", home)
    writeFile(home / "mcp.json", """{"servers": [
      {"name": "o", "url": "https://h2/m", "oauth": true}]}""")
    assert runCommand(@["mcp", "login", "nope"]) == 1
    assert runCommand(@["mcp", "login", "o"]) == 1
    restoreEnv(saved)
    removeDir(home)

  test "mcp with the wrong shape exits 1 (no longer a stub)":
    let saved = scrubEnv()
    let home = freshHome("waku-mcp-cli-shape")
    putEnv("WAKU_HOME", home)
    assert runCommand(@["mcp", "login"]) == 1
    assert runCommand(@["mcp", "bogus", "extra", "args"]) == 1
    restoreEnv(saved)
    removeDir(home)

## Phase 6c wiring: `runMcpCmd` passes `oauthFlowWith` over the live
## adapters, so an oauth login reaches the browser flow instead of the
## honest no-seam refusal. Offline only: the flow below is the exact
## `oauthFlowWith` constructor the binary passes, over recorded seams
## (no socket, no browser, no clock) — the live adapters are never
## called here.

suite "phase 6c oauth wiring":
  test "oauthFlowWith over recorded seams signs in without the seam error":
    let home = freshHome("waku-cli-oauth-wired")
    writeFile(home / "mcp.json", """{"servers": [
      {"name": "o", "url": "https://rs.example/mcp", "oauth": true}]}""")
    let get: HttpGetFn = proc(url, bearer: string): tuple[status: int,
        body: string] {.closure.} =
      if url.endsWith("/.well-known/oauth-protected-resource/mcp"):
        return (200,
          """{"authorization_servers": ["https://idp.example"]}""")
      if url == "https://idp.example/.well-known/oauth-authorization-server":
        return (200,
          """{"authorization_endpoint": "https://idp.example/authorize",
          "token_endpoint": "https://idp.example/token",
          "registration_endpoint": "https://idp.example/register"}""")
      return (404, "{}")
    let post: HttpPostFn = proc(url, body, sessionId,
        bearer: string): HttpResult {.closure.} =
      if url == "https://idp.example/register":
        return HttpResult(status: 201,
          body: """{"client_id": "cid123"}""", sessionId: "")
      assert url == "https://idp.example/token"
      return HttpResult(status: 200,
        body: """{"access_token": "tok"}""", sessionId: "")
    var browserUrl = ""
    let browser: BrowserFn = proc(url: string): bool {.closure.} =
      browserUrl = url
      return true
    let wait: CallbackWaitFn = proc(port: int, path: string,
        maxAttempts: int): string {.closure.} =
      var state = ""
      let q = browserUrl.split('?')
      if q.len > 1:
        for part in q[1].split('&'):
          if part.startsWith("state="):
            state = part[6 .. ^1]
      return "/callback?code=authcode123&state=" & state
    let rng: RandIntFn = proc(maxExclusive: int): int {.closure.} =
      7 mod maxExclusive
    var env = initTable[string, string]()
    let flow = oauthFlowWith(post, get, browser, wait, rng)
    let (ok, msg) = mcpLogin(home, "o", env, nil, nil, 1700000000'i64,
      30.0, flow)
    assert ok
    assert "unknown account" in msg
    assert "OAuthFlowFn" notin msg
    assert browserUrl.startsWith("https://idp.example/authorize?")
    removeDir(home)

suite "phase 15 evals turns command":
  test "a bad window names the choices and exits 2":
    let saved = scrubEnv()
    let home = freshHome("waku-cli-evals-badwin")
    assert runEvalsTurnsCmd(home, @["--window", "fortnight"]) == 2
    restoreEnv(saved)
    removeDir(home)

  test "a dangling --window names the choices and exits 2":
    let saved = scrubEnv()
    let home = freshHome("waku-cli-evals-dangwin")
    assert runEvalsTurnsCmd(home, @["--window"]) == 2
    restoreEnv(saved)
    removeDir(home)

  test "turns print offline from the home's traces":
    let saved = scrubEnv()
    let home = freshHome("waku-cli-evals-turns")
    createDir(home / "traces")
    putEnv("WAKU_HOME", home)
    assert runEvalsTurnsCmd(home, @[]) == 0
    assert runEvalsTurnsCmd(home, @["--window", "all"]) == 0
    restoreEnv(saved)
    removeDir(home)

  test "evals routes to turns, bare evals prints usage":
    assert runCommand(@["evals"]) == 1

suite "slice 2b worker role":
  test "a gather task answers with the worker's child lines":
    let task = makeTaskLine("t_a", "t_b", "gather news", "", 1000, 1)
    let fake: GatherFn = proc(): JsonNode = %*{"digest": "five things",
      "draft_path": "/tmp/draft.md"}
    let lines = workerChildLines("gather", $task, fake)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["type"].getStr() == "done"
    assert lines[1]["payload"]["reply"].getStr() == "five things"
    assert lines[1]["trace_id"].getStr() == "t_a"
    assert lines[1]["turn_id"].getStr() == "t_b"

  test "an agent with no worker answers one error line and never gathers":
    var called = false
    let fake: GatherFn = proc(): JsonNode =
      called = true
      newJObject()
    let lines = workerChildLines("nope", "", fake)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert "no worker" in lines[0]["payload"]["message"].getStr()
    assert not called

  test "an unreadable line answers one error line, never a raise":
    let lines = workerChildLines("gather", "not json",
      proc(): JsonNode = newJObject())
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert "not JSON" in lines[0]["payload"]["message"].getStr()

  test "a structurally invalid task answers one error line":
    let lines = workerChildLines("gather", """{"v": 9}""",
      proc(): JsonNode = newJObject())
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert "invalid task" in lines[0]["payload"]["message"].getStr()

  test "dispatch: a plugin worker needs an app like gather and brief":
    # Unknown agents answer without an app; a plugin agent builds one
    # first (key missing here), so without a key it exits 1 instead.
    let saved = scrubEnv()
    let home = freshHome("waku-cli-worker-plugnokey")
    assert runCommand(@["--role", "worker", "--agent", "plugin:ghost"],
      home) == 1
    assert not fileExists(home / "state.db")
    restoreEnv(saved)
    removeDir(home)

  test "dispatch: a worker for an unknown agent exits 0 without an app":
    let saved = scrubEnv()
    let home = freshHome("waku-cli-worker-unknown")
    # No app, no stdin read: the line is the answer, and an error line
    # carries no reply so the parent fails open to its own loop.
    assert runCommand(@["--role", "worker", "--agent", "nope"], home) == 0
    assert not fileExists(home / ".env")
    restoreEnv(saved)
    removeDir(home)

  test "dispatch: a non-worker role prints usage and exits 1":
    assert runCommand(@["--role", "bogus"]) == 1

  test "dispatch: --role orchestrator is the default process (alias)":
    # The orchestrator takes no role flag by design (Lot-1): the flag is
    # accepted and stripped, then dispatch continues as without it.
    assert runCommand(@["--role", "orchestrator", "--help"]) == 0
    assert runCommand(@["--role", "orchestrator", "bogus"]) == 1

suite "slice 9 headless worker":
  test "the worker app holds settings, a client and a silent tracer only":
    # Slice 9: the worker builds no runtime data. `buildCliApp` opens
    # `state.db`, wires tools/plugins/memory; `buildWorkerApp` must do
    # none of that — the orchestrator owns every write of a turn.
    let saved = scrubEnv()
    let home = freshHome("waku-cli-worker-app")
    putEnv("WAKU_HOME", home)
    putEnv("WAKU_PROVIDER", "anthropic")
    putEnv("ANTHROPIC_API_KEY", "worker-fixture-key")
    let w = buildWorkerApp(home)
    assert w.db.isNil
    assert w.tools.tools.len == 0
    assert w.hostFns.isNil
    assert w.tracer.silent
    assert not fileExists(home / "state.db")
    var left: seq[string] = @[]
    for kind, path in walkDir(home):
      left.add(extractFilename(path))
    assert left.len == 0
    restoreEnv(saved)
    removeDir(home)

  test "a worker app still refuses with the config fix":
    let saved = scrubEnv()
    let home = freshHome("waku-cli-worker-nokey")
    putEnv("WAKU_HOME", home)
    try:
      discard buildWorkerApp(home)
      assert false, "must raise"
    except ClientConfigError as exc:
      assert "No API key for provider 'anthropic'" in exc.msg
    assert not fileExists(home / "state.db")
    restoreEnv(saved)
    removeDir(home)

var captureCounter = 0

proc captureRun(body: proc(): int): tuple[code: int, outText, errText: string] =
  ## Run one in-process command with stdout and stderr redirected to files.
  ## The C streams keep their buffers; fd 1/2 are swapped under them so the
  ## same `echo`/`stderr.writeLine` the binary uses is what gets pinned.
  inc captureCounter
  let dir = freshHome("waku-cli-capture-" & $getCurrentProcessId() & "-" &
    $captureCounter)
  let outPath = dir / "stdout"
  let errPath = dir / "stderr"
  flushFile(stdout)
  flushFile(stderr)
  let savedOut = posix.dup(1)
  let savedErr = posix.dup(2)
  let outFd = posix.open(outPath.cstring,
    O_WRONLY or O_CREAT or O_TRUNC, 0o600)
  let errFd = posix.open(errPath.cstring,
    O_WRONLY or O_CREAT or O_TRUNC, 0o600)
  doAssert savedOut >= 0 and savedErr >= 0 and outFd >= 0 and errFd >= 0
  doAssert posix.dup2(outFd, 1) >= 0
  doAssert posix.dup2(errFd, 2) >= 0
  discard posix.close(outFd)
  discard posix.close(errFd)
  try:
    result.code = body()
  finally:
    flushFile(stdout)
    flushFile(stderr)
    discard posix.dup2(savedOut, 1)
    discard posix.dup2(savedErr, 2)
    discard posix.close(savedOut)
    discard posix.close(savedErr)
  result.outText = readFile(outPath)
  result.errText = readFile(errPath)
  removeDir(dir)

proc withNonTtyStdin(body: proc(): int): int =
  ## Redirect fd 0 to /dev/null so `stdinIsTty` is false regardless of
  ## how the test runner invoked this suite.
  let savedIn = posix.dup(0)
  let devNull = posix.open("/dev/null".cstring, O_RDONLY)
  doAssert savedIn >= 0 and devNull >= 0
  doAssert posix.dup2(devNull, 0) >= 0
  discard posix.close(devNull)
  try:
    result = body()
  finally:
    discard posix.dup2(savedIn, 0)
    discard posix.close(savedIn)

proc fileHashes(home: string): seq[string] =
  for path in walkDirRec(home):
    if fileExists(path):
      result.add(relativePath(path, home) & "=" &
        sha256Hex(readFile(path)))
  result.sort()

const
  capId1 = "cr_0000000000000001"
  capId2 = "cr_0000000000000002"
  capMissingId = "cr_0000000000000099"
  capGenericUsage =
    "Usage: waku capability-request list|show <request-id>|reject <request-id>|check <request-id>|publish <request-id>|reconcile <request-id>|resolve <request-id>"
  capShowUsage = "Usage: waku capability-request show <request-id>"
  capRejectUsage = "Usage: waku capability-request reject <request-id>"
  capCheckUsage = "Usage: waku capability-request check <request-id>"
  capPublishUsage = "Usage: waku capability-request publish <request-id> [--repo owner/name] [--allow-unchecked] [--allow-duplicate]"
  capReconcileUsage = "Usage: waku capability-request reconcile <request-id>"
  capResolveUsage = "Usage: waku capability-request resolve <request-id> --url <issue-url>|--not-created"

proc seedCapabilityRequest(home, requestId, state, title: string,
    target = "o/r", body = "Body.\n", publication: JsonNode = nil,
    dedupe: JsonNode = nil): string =
  let dir = home / "capability-requests"
  createDir(dir)
  result = dir / (requestId & ".json")
  var doc = newJObject()
  doc["schema_version"] = %1
  doc["request_id"] = %requestId
  doc["fingerprint"] = %("fp-" & requestId)
  doc["state"] = %state
  doc["title"] = %title
  doc["goal"] = %"goal"
  doc["missing_capability"] = %"missing"
  doc["expected_outcome"] = %"outcome"
  doc["attempted_tools"] = newJArray()
  doc["acceptance_criteria"] = newJArray()
  doc["footprint_rung"] = %""
  doc["target_repo"] = %target
  doc["issue_body"] = %body
  doc["created_at"] = %"2000-01-01T00:00:00Z"
  doc["updated_at"] = %"2000-01-01T00:00:00Z"
  doc["dedupe"] = if dedupe.isNil: newJNull() else: dedupe
  doc["publication"] = if publication.isNil: newJNull() else: publication
  writeFile(result, pretty(doc, 2) & "\n")

proc a2aSocketExists(path: string): bool =
  ## Existence for a socket file: `fileExists` is false for one (it is
  ## not a regular file), so this is `getFileInfo` on a special file.
  try:
    let info = getFileInfo(path)
    info.kind == pcFile and info.isSpecial
  except OSError:
    false

suite "T2 graph-builder a2a entrypoint":
  # `serveGraphBuilderA2a` is exported for these pins. The gate and
  # bind paths below never invoke its turn closure (no client
  # connects), so a zero `Waku` suffices and no model is called. The
  # two successful binds run to the 1000 ms deadline the entrypoint
  # accepts as its minimum; that second is the cost of the pin.

  test "a unix socket with no port still binds and serves":
    let saved = scrubEnv([a2aPortEnv, a2aTokenEnv, a2aDeadlineEnv,
      a2aSockEnv])
    let path = mintA2aSocketPath()
    defer: removeMintedA2aSocket(path)
    putEnv(a2aSockEnv, path)
    putEnv(a2aTokenEnv, "tok")
    putEnv(a2aDeadlineEnv, "1000")
    var w: Waku
    let served = serveGraphBuilderA2a(w, "graph-builder:test-skill")
    check served.bound
    check not served.terminal
    # `serveA2aUnix` unlinked its socket file on the way out.
    check not a2aSocketExists(path)
    restoreEnv(saved)

  test "an empty token refuses unix before anything is served":
    let saved = scrubEnv([a2aPortEnv, a2aTokenEnv, a2aDeadlineEnv,
      a2aSockEnv])
    let path = mintA2aSocketPath()
    defer: removeMintedA2aSocket(path)
    putEnv(a2aSockEnv, path)
    putEnv(a2aDeadlineEnv, "1000")
    var w: Waku
    let served = serveGraphBuilderA2a(w, "graph-builder:test-skill")
    check not served.bound
    check not served.terminal
    check not a2aSocketExists(path)
    restoreEnv(saved)

  test "a unix bind failure falls back even with a usable port":
    let saved = scrubEnv([a2aPortEnv, a2aTokenEnv, a2aDeadlineEnv,
      a2aSockEnv])
    let home = freshHome("waku-cli-a2a-unix-bindfail")
    putEnv(a2aSockEnv, home / "missing" / "s.sock")
    putEnv(a2aTokenEnv, "tok")
    putEnv(a2aPortEnv, $reserveLoopbackPort())
    putEnv(a2aDeadlineEnv, "1000")
    var w: Waku
    let served = serveGraphBuilderA2a(w, "graph-builder:test-skill")
    check not served.bound
    check not served.terminal
    restoreEnv(saved)
    removeDir(home)

  test "tcp still binds when no socket path is set":
    let saved = scrubEnv([a2aPortEnv, a2aTokenEnv, a2aDeadlineEnv,
      a2aSockEnv])
    putEnv(a2aPortEnv, $reserveLoopbackPort())
    putEnv(a2aTokenEnv, "tok")
    putEnv(a2aDeadlineEnv, "1000")
    var w: Waku
    let served = serveGraphBuilderA2a(w, "graph-builder:test-skill")
    check served.bound
    check not served.terminal
    restoreEnv(saved)

suite "Phase 1 capability-request CLI":
  test "empty list prints the empty-store sentence and changes nothing":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-empty")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "list"], home))
    check run.code == 0
    check run.outText == "No capability requests.\n"
    check run.errText == ""
    check fileHashes(home) == before

  test "list prints sorted rows and a recorded published URL":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-list")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    discard seedCapabilityRequest(home, capId2, "published", "Add PDF",
      "o/r2", publication = %*{"url": "https://github.com/o/r2/issues/7"})
    discard seedCapabilityRequest(home, capId1, "draft", "Add RSS")
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "list"], home))
    check run.code == 0
    check run.outText == capId1 & "  draft  Add RSS  o/r\n" &
      capId2 & "  published  Add PDF  o/r2" &
      "  https://github.com/o/r2/issues/7\n"
    check run.errText == ""
    check fileHashes(home) == before

  test "show prints the metadata header then the issue body verbatim":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-show")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    let body = "<!-- waku-capability-request: " & capId1 &
      " -->\n\nBody line.\n"
    discard seedCapabilityRequest(home, capId1, "draft", "Add RSS",
      body = body)
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "show", capId1], home))
    check run.code == 0
    check run.outText == "Request: " & capId1 &
      "\nState: draft\nTarget: o/r\nTitle: Add RSS\n\n" & body
    check run.errText == ""
    check fileHashes(home) == before

  test "show rejects unknown ids and bad arity on stderr without writes":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-show-err")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    discard seedCapabilityRequest(home, capId1, "draft", "Add RSS")
    let before = fileHashes(home)
    let unknown = captureRun(proc(): int =
      runCommand(@["capability-request", "show", capMissingId], home))
    check unknown.code == 1
    check unknown.outText == ""
    check unknown.errText == "Capability request '" & capMissingId &
      "' was not found. Nothing was saved.\n"
    let missing = captureRun(proc(): int =
      runCommand(@["capability-request", "show"], home))
    check missing.code == 1
    check missing.outText == ""
    check missing.errText == capShowUsage & "\n"
    let extra = captureRun(proc(): int =
      runCommand(@["capability-request", "show", capId1, "extra"], home))
    check extra.code == 1
    check extra.outText == ""
    check extra.errText == capShowUsage & "\n"
    check fileHashes(home) == before

  test "reject marks a draft rejected and keeps the rest of the file":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-reject")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    let body = "<!-- waku-capability-request: " & capId1 &
      " -->\n\nBody line.\n"
    let path = seedCapabilityRequest(home, capId1, "draft", "Add RSS",
      body = body)
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "reject", capId1], home))
    check run.code == 0
    check run.outText == "Rejected " & capId1 & ".\n"
    check run.errText == ""
    let stored = parseJson(readFile(path))
    check stored["state"].getStr() == "rejected"
    check stored["title"].getStr() == "Add RSS"
    check stored["goal"].getStr() == "goal"
    check stored["issue_body"].getStr() == body
    check stored["created_at"].getStr() == "2000-01-01T00:00:00Z"
    check stored["updated_at"].getStr() != "2000-01-01T00:00:00Z"
    check fileHashes(home).len == before.len

  test "reject of an already rejected draft changes no file":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-reject-again")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    discard seedCapabilityRequest(home, capId1, "rejected", "Add RSS")
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "reject", capId1], home))
    check run.code == 0
    check run.outText == "Capability request '" & capId1 &
      "' is already rejected.\n"
    check run.errText == ""
    check fileHashes(home) == before

  test "reject refuses a published draft and bad ids without writes":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-reject-err")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    discard seedCapabilityRequest(home, capId1, "published", "Add RSS",
      publication = %*{"url": "https://github.com/o/r/issues/7"})
    let before = fileHashes(home)
    let published = captureRun(proc(): int =
      runCommand(@["capability-request", "reject", capId1], home))
    check published.code == 1
    check published.outText == ""
    check published.errText == "Capability request '" & capId1 &
      "' is in state 'published' and cannot be rejected. " &
      "Nothing was saved.\n"
    let unknown = captureRun(proc(): int =
      runCommand(@["capability-request", "reject", capMissingId], home))
    check unknown.code == 1
    check unknown.outText == ""
    check unknown.errText == "Capability request '" & capMissingId &
      "' was not found. Nothing was saved.\n"
    let missing = captureRun(proc(): int =
      runCommand(@["capability-request", "reject"], home))
    check missing.code == 1
    check missing.outText == ""
    check missing.errText == capRejectUsage & "\n"
    let extra = captureRun(proc(): int =
      runCommand(@["capability-request", "reject", capId1, "extra"], home))
    check extra.code == 1
    check extra.outText == ""
    check extra.errText == capRejectUsage & "\n"
    check fileHashes(home) == before

  test "unknown subcommand and list extra args print the generic usage":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-generic")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    let before = fileHashes(home)
    for args in @[
        @["capability-request"],
        @["capability-request", "bogus"],
        @["capability-request", "list", "extra"]]:
      let run = captureRun(proc(): int = runCommand(args, home))
      check run.code == 1
      check run.outText == ""
      check run.errText == capGenericUsage & "\n"
    check fileHashes(home) == before

  test "list reports a scan error on stderr and changes no file":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-scan")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    let dir = home / "capability-requests"
    createDir(dir)
    let corrupt = dir / (capId1 & ".json")
    writeFile(corrupt, "{not json\n")
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "list"], home))
    check run.code == 1
    check run.outText == ""
    check run.errText == "Could not scan capability requests at " & corrupt &
      ": invalid JSON. Nothing was saved.\n"
    check fileHashes(home) == before

  test "help names capability-request and mcp still dispatches identically":
    let saved = scrubEnv()
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-help")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    let help = captureRun(proc(): int = runCommand(@["--help"], home))
    check help.code == 0
    check help.errText == ""
    check "  capability-request\n" in help.outText
    check "  waku capability-request list|show <request-id>|reject <request-id>|check <request-id>|publish <request-id>|reconcile <request-id>|resolve <request-id>\n" in help.outText
    let mcp = captureRun(proc(): int = runCommand(@["mcp"], home))
    check mcp.code == 0
    check mcp.errText == ""
    check mcp.outText.strip == "No MCP servers configured. See " &
      "docs/integrations.md, or write " & (home / "mcp.json")
    check fileHashes(home).len == 0

suite "Phase 2 capability-request CLI":
  test "check with GitHub disabled prints exact refusal and keeps bytes":
    let saved = scrubEnv(["WAKU_GH_TOOL", "WAKU_GH_REPO"])
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-check-disabled")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    discard seedCapabilityRequest(home, capId1, "draft", "Add RSS")
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "check", capId1], home))
    check run.code == 1
    check run.outText == ""
    check run.errText == "Duplicate check unavailable: GitHub tool is " &
      "disabled (set WAKU_GH_TOOL=1 to enable it). Nothing was saved.\n"
    check fileHashes(home) == before

  test "check handler prints verdict and evidence and records checked":
    let home = freshHome("waku-cli-cap-check-ok")
    defer: removeDir(home)
    let path = seedCapabilityRequest(home, capId1, "draft", "Add RSS")
    var calls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      inc calls
      if calls == 1:
        %*{"stop_reason": "tool_use", "usage": {"in": 1, "out": 1}, "content": [{"type": "tool_use", "id": "call_1", "name": "github_read", "input": {"command": "issue search", "query": "rss", "state": "all"}}]}
      else:
        %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1}, "content": [{"type": "text", "text": "{\"verdict\":\"related\",\"candidates\":[{\"number\":7,\"url\":\"https://github.com/o/r/issues/7\",\"state\":\"closed\",\"title\":\"Read RSS\",\"reason\":\"overlaps on feeds\"}]}"}]})
    let seams = CapabilityRequestSeams(
      ghEnabled: true,
      ghRun: proc(argv: seq[string]): tuple[ok: bool, text: string] {.closure.} = (true, "[{\"number\": 7, \"title\": \"Read RSS\", \"state\": \"CLOSED\", \"author\": {\"login\": \"ann\"}, \"updatedAt\": \"2026-12-20T00:00:00Z\", \"url\": \"https://github.com/o/r/issues/7\"}]"),
      model: "test-model",
      client: client,
      now: proc(): string {.closure.} = "2026-12-22T12:00:00Z")
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCapabilityRequestCmd(home, @["check", capId1], seams))
    check run.code == 0
    check run.outText == "Checked capability request " & capId1 &
      ": verdict related (1 candidates). Nothing was published.\n" &
      "#7 [closed] Read RSS — overlaps on feeds\n" &
      "  https://github.com/o/r/issues/7\n"
    check run.errText == ""
    let stored = parseJson(readFile(path))
    check stored["state"].getStr() == "checked"
    check stored["dedupe"]["verdict"].getStr() == "related"
    check stored["updated_at"].getStr() == "2026-12-22T12:00:00Z"
    check fileHashes(home).len == before.len

  test "check surfaces the underlying CLI client config error":
    let saved = scrubEnv(["WAKU_GH_TOOL", "WAKU_GH_REPO"])
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-check-config")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    putEnv("WAKU_GH_TOOL", "1")
    putEnv("WAKU_PROVIDER", "bogus-provider")
    discard seedCapabilityRequest(home, capId1, "draft", "Add RSS")
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "check", capId1], home))
    check run.code == 1
    check run.outText == ""
    check run.errText.startsWith("Duplicate check unavailable: no model " &
      "client is configured: ")
    check "Unknown WAKU_PROVIDER 'bogus-provider'" in run.errText
    check run.errText.endsWith(" Nothing was saved.\n")
    check fileHashes(home) == before

  test "check refuses bad arity with its usage line":
    let home = freshHome("waku-cli-cap-check-arity")
    defer: removeDir(home)
    let run = captureRun(proc(): int =
      runCapabilityRequestCmd(home, @["check"]))
    check run.code == 1
    check run.outText == ""
    check run.errText == capCheckUsage & "\n"

suite "Phase 3 capability-request CLI":
  test "confirmStreamsTty requires stdin and stdout ttys":
    check confirmStreamsTty(true, true)
    check not confirmStreamsTty(true, false)

  test "publish with GitHub disabled prints exact refusal and keeps bytes":
    let saved = scrubEnv(["WAKU_GH_TOOL", "WAKU_GH_REPO"])
    defer: restoreEnv(saved)
    let home = freshHome("waku-cli-cap-publish-disabled")
    defer: removeDir(home)
    putEnv("WAKU_HOME", home)
    discard seedCapabilityRequest(home, capId1, "checked", "Add RSS",
      dedupe = %*{"verdict": "new", "candidates": []})
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCommand(@["capability-request", "publish", capId1], home))
    check run.code == 1
    check run.outText == ""
    check run.errText == "Publication unavailable: GitHub tool is " &
      "disabled (set WAKU_GH_TOOL=1 to enable it). Nothing was saved.\n"
    check fileHashes(home) == before

  test "publish missing overrides name the needed flag without calls or writes":
    let home = freshHome("waku-cli-cap-publish-override")
    defer: removeDir(home)
    var calls = 0
    let run: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      inc calls
      (true, "https://github.com/o/r/issues/7")
    let seams = CapabilityRequestSeams(ghEnabled: true, ghRun: run,
      now: proc(): string {.closure.} = "2026-12-22T12:00:00Z")
    discard seedCapabilityRequest(home, capId1, "draft", "Add RSS")
    let before = fileHashes(home)
    let unchecked = captureRun(proc(): int =
      runCapabilityRequestCmd(home, @["publish", capId1], seams))
    check unchecked.code == 1
    check unchecked.outText == ""
    check unchecked.errText == "Capability request '" & capId1 &
      "' has no completed check or an unknown verdict; pass " &
      "--allow-unchecked to publish it anyway. Nothing was sent.\n"
    check calls == 0
    check fileHashes(home) == before
    discard seedCapabilityRequest(home, capId2, "checked", "Add PDF",
      dedupe = %*{"verdict": "duplicate", "candidates": []})
    let beforeDup = fileHashes(home)
    let duplicate = captureRun(proc(): int =
      runCapabilityRequestCmd(home, @["publish", capId2], seams))
    check duplicate.code == 1
    check duplicate.outText == ""
    check duplicate.errText == "Capability request '" & capId2 &
      "' has verdict duplicate; pass --allow-duplicate to publish it " &
      "anyway. Nothing was sent.\n"
    check calls == 0
    check fileHashes(home) == beforeDup

  test "publish reconcile and resolve reject unknown flags with usage":
    let home = freshHome("waku-cli-cap-p3-usage")
    defer: removeDir(home)
    discard seedCapabilityRequest(home, capId1, "draft", "Add RSS")
    let before = fileHashes(home)
    let cases = @[
      (@["publish"], capPublishUsage),
      (@["publish", capId1, "--bogus"], capPublishUsage),
      (@["publish", capId1, "--repo"], capPublishUsage),
      (@["reconcile"], capReconcileUsage),
      (@["reconcile", capId1, "extra"], capReconcileUsage),
      (@["resolve"], capResolveUsage),
      (@["resolve", capId1], capResolveUsage),
      (@["resolve", capId1, "--url"], capResolveUsage),
      (@["resolve", capId1, "--url", "https://github.com/o/r/issues/7",
        "--not-created"], capResolveUsage)
    ]
    for (args, usage) in cases:
      let run = captureRun(proc(): int =
        runCapabilityRequestCmd(home, args))
      check run.code == 1
      check run.outText == ""
      check run.errText == usage & "\n"
    check fileHashes(home) == before

  test "publish prints preview then accepts confirmation and records published":
    let home = freshHome("waku-cli-cap-publish-ok")
    defer: removeDir(home)
    let path = seedCapabilityRequest(home, capId1, "checked", "Add RSS",
      dedupe = %*{"verdict": "related", "candidates": [{
        "number": 7, "url": "https://github.com/o/r/issues/7",
        "state": "closed", "title": "Read RSS",
        "reason": "overlaps on feeds"}]})
    var calls: seq[seq[string]] = @[]
    let runner: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      calls.add(argv)
      (true, "https://github.com/o/r/issues/42")
    let seams = CapabilityRequestSeams(
      ghEnabled: true, ghRun: runner,
      now: proc(): string {.closure.} = "2026-12-22T12:00:00Z",
      confirm: proc(): bool {.closure.} = true)
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCapabilityRequestCmd(home, @["publish", capId1], seams))
    check run.code == 0
    check run.outText == "Repository: o/r\nTitle: Add RSS\n\nBody.\n\n" &
      "Evidence: related (1 candidates)\n" &
      "#7 [closed] Read RSS — overlaps on feeds\n" &
      "  https://github.com/o/r/issues/7\n" &
      "Published: https://github.com/o/r/issues/42\n"
    check run.errText == ""
    check calls.len == 1
    check calls[0].len == 9
    check calls[0][0 .. 7] == @["gh", "issue", "create", "--repo", "o/r",
      "--title", "Add RSS", "--body-file"]
    check calls[0][8].startsWith(home / "capability-requests" /
      "publish-body-")
    check calls[0][8].endsWith(".md")
    check not fileExists(calls[0][8])
    let stored = parseJson(readFile(path))
    check stored["state"].getStr() == "published"
    check stored["publication"]["url"].getStr() ==
      "https://github.com/o/r/issues/42"
    check stored["publication"]["number"].getInt() == 42
    check stored["publication"]["target_repo"].getStr() == "o/r"
    check stored["publication"]["source"].getStr() == "cli"
    check stored["publication"]["published_at"].getStr() ==
      "2026-12-22T12:00:00Z"
    check stored["updated_at"].getStr() == "2026-12-22T12:00:00Z"
    check fileHashes(home).len == before.len

  test "publish dispatch leaves ghRun nil so PATH-empty refuses before tty":
    let saved = scrubEnv(["WAKU_GH_TOOL", "WAKU_GH_REPO"])
    let home = freshHome("waku-cli-cap-publish-nogh")
    let savedPath = getEnv("PATH")
    var run: tuple[code: int, outText, errText: string]
    var before: seq[string] = @[]
    var after: seq[string] = @[]
    try:
      putEnv("WAKU_HOME", home)
      putEnv("WAKU_GH_TOOL", "1")
      discard seedCapabilityRequest(home, capId1, "checked", "Add RSS",
        dedupe = %*{"verdict": "new", "candidates": []})
      before = fileHashes(home)
      putEnv("PATH", "")
      run = captureRun(proc(): int =
        withNonTtyStdin(proc(): int =
          runCommand(@["capability-request", "publish", capId1], home)))
      after = fileHashes(home)
    finally:
      putEnv("PATH", savedPath)
      restoreEnv(saved)
      removeDir(home)
    check run.code == 1
    check run.outText == ""
    check run.errText == "The gh CLI is not installed. Install it " &
      "(brew install gh) and run `gh auth login`.\n"
    check after == before

  test "publish cancellation prints Cancelled and leaves bytes unchanged":
    let home = freshHome("waku-cli-cap-publish-cancel")
    defer: removeDir(home)
    discard seedCapabilityRequest(home, capId1, "checked", "Add RSS",
      dedupe = %*{"verdict": "new", "candidates": []})
    var calls = 0
    let runner: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      inc calls
      (true, "https://github.com/o/r/issues/42")
    let seams = CapabilityRequestSeams(
      ghEnabled: true, ghRun: runner,
      confirm: proc(): bool {.closure.} = false)
    let before = fileHashes(home)
    let run = captureRun(proc(): int =
      runCapabilityRequestCmd(home, @["publish", capId1], seams))
    check run.code == 0
    check run.outText == "Repository: o/r\nTitle: Add RSS\n\nBody.\n\n" &
      "Evidence: new (0 candidates)\n" &
      "Cancelled. No issue was created.\n"
    check run.errText == ""
    check calls == 0
    check fileHashes(home) == before

  test "reconcile and resolve update publish_unknown through the CLI":
    let home = freshHome("waku-cli-cap-reconcile")
    defer: removeDir(home)
    let path = seedCapabilityRequest(home, capId1, "publish_unknown",
      "Add RSS", publication = %*{"attempted_at":
        "2026-12-22T11:00:00Z", "target_repo": "o/r",
        "content_hash": "h", "source": "cli", "error": "network down"})
    var seenArgv: seq[string] = @[]
    let runner: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      seenArgv = argv
      (true, "[{\"number\": 7, \"title\": \"Add RSS\", \"state\": \"OPEN\", \"author\": {\"login\": \"a\"}, \"updatedAt\": \"2026-12-20T00:00:00Z\", \"url\": \"https://github.com/o/r/issues/7\"}]")
    let seams = CapabilityRequestSeams(ghEnabled: true, ghRun: runner,
      now: proc(): string {.closure.} = "2026-12-22T12:00:00Z")
    let run = captureRun(proc(): int =
      runCapabilityRequestCmd(home, @["reconcile", capId1], seams))
    check run.code == 0
    check run.outText == "Reconciled capability request " & capId1 &
      ": published https://github.com/o/r/issues/7\n"
    check run.errText == ""
    check seenArgv == @["gh", "issue", "list", "--search=" & capId1,
      "--state", "all", "--repo", "o/r", "--limit", "50", "--json",
      "number,title,state,author,updatedAt,url"]
    let stored = parseJson(readFile(path))
    check stored["state"].getStr() == "published"
    check stored["publication"]["source"].getStr() == "reconcile"
    check stored["publication"]["resolved_at"].getStr() ==
      "2026-12-22T12:00:00Z"

    let home2 = freshHome("waku-cli-cap-resolve")
    defer: removeDir(home2)
    let path2 = seedCapabilityRequest(home2, capId1, "publish_unknown",
      "Add RSS", publication = %*{"attempted_at":
        "2026-12-22T11:00:00Z", "target_repo": "o/r",
        "content_hash": "h", "source": "cli", "error": "network down"})
    let seams2 = CapabilityRequestSeams(
      now: proc(): string {.closure.} = "2026-12-22T12:00:00Z")
    let resolved = captureRun(proc(): int =
      runCapabilityRequestCmd(home2, @["resolve", capId1, "--url",
        "https://github.com/o/r/issues/9"], seams2))
    check resolved.code == 0
    check resolved.outText == "Resolved capability request " & capId1 &
      ": published https://github.com/o/r/issues/9\n"
    check resolved.errText == ""
    let stored2 = parseJson(readFile(path2))
    check stored2["state"].getStr() == "published"
    check stored2["publication"]["number"].getInt() == 9
    check stored2["publication"]["source"].getStr() == "manual"

    let home3 = freshHome("waku-cli-cap-resolve-not-created")
    defer: removeDir(home3)
    let path3 = seedCapabilityRequest(home3, capId1, "publish_unknown",
      "Add RSS", publication = %*{"attempted_at":
        "2026-12-22T11:00:00Z", "target_repo": "o/r",
        "content_hash": "h", "source": "cli", "error": "network down"})
    let notCreated = captureRun(proc(): int =
      runCapabilityRequestCmd(home3, @["resolve", capId1,
        "--not-created"], seams2))
    check notCreated.code == 0
    check notCreated.outText == "Resolved capability request " & capId1 &
      ": not created (state draft).\n"
    check notCreated.errText == ""
    let stored3 = parseJson(readFile(path3))
    check stored3["state"].getStr() == "draft"
    check stored3["publication"]["not_created"].getBool()
    check stored3["publication"]["source"].getStr() == "manual"

    let beforeBad = fileHashes(home3)
    let badUrl = captureRun(proc(): int =
      runCapabilityRequestCmd(home3, @["resolve", capId1, "--url",
        "https://github.com/other/repo/issues/9"], seams2))
    check badUrl.code == 1
    check badUrl.outText == ""
    check badUrl.errText == "Capability request '" & capId1 &
      "' is in state 'draft' and cannot be resolved. Only " &
      "publish_unknown requests can be resolved. Nothing was saved.\n"
    check fileHashes(home3) == beforeBad
