## Phase 9c tests: the built binary, as a black box.
##
## Phases 9a and 9b pinned the port from the INSIDE — `import ../src/x`,
## then call the same proc the CLI calls. That proves the modules agree
## with each other. It cannot see a dispatch that drops an argument, an
## exit code nobody reads, or a sentence that drifted away from the
## Python line it copies. This suite runs `nim/waku` itself, through
## `osproc`, and compares what a person at the terminal would see: exit
## codes, stdout, stderr.
##
## Three rules keep those comparisons honest:
##
## 1. LOCAL AND OFFLINE. Every child is the binary beside these tests,
##    spawned by `runBinary` and nothing else — no shell, no network, no
##    install. The PROCESS pins skip when that binary is missing
##    (`nimble test` runs before `nimble build` in this repo's own flow),
##    with the guard `tests/test_phase0c.nim:89` and
##    `tests/test_embed.nim:96` already use, and the skip prints why
##    rather than reporting a green run that tested nothing.
##
## 2. AN ENVIRONMENT BUILT HERE, NOT INHERITED. `blackboxEnv` hands each
##    child its own table: `PATH`, `WAKU_PROVIDER=anthropic`, and every
##    credential var PRESENT BUT EMPTY. Empty rather than absent on
##    purpose: `loadDotenvFile` keeps a variable that is already set
##    (`src/config.nim:152`), so a set-but-empty entry is what stops a
##    checkout `.env` from handing a real key to a pin that must watch a
##    refusal. The one pin that wants a key sets a fixture value, which the
##    same rule leaves the file unable to overwrite.
##
## 3. ONE WORKING-DIRECTORY ASSUMPTION, and it is `nim/`. The child runs
##    there because that is where `nimble build` leaves the binary (the
##    path `.gitignore:50` ignores) and where `findProvidersToml`'s second
##    candidate, `../data/providers.toml`, reaches the checkout — so the
##    `connections` pins read the real registry instead of an honest
##    rejection. Every other path in this file is anchored to
##    `currentSourcePath()`, so the suite reads the same tree whether it
##    was compiled from `nim/` or from the repo root.
##
## The second suite is the divergence pin. `pythonPinnedGet` and
## `pythonPinnedPost` in `src/dashboard/actions.nim` are hand copies of the
## contract in `data/dashboard_routes.json`, and this suite compares the
## two. The contract is the port's own file: a missing contract fails
## instead of skipping. If the two sets HAVE diverged, that is a finding
## to report — this suite never rewrites either side.
##
## ONE DIVERGENCE IS ALREADY ON RECORD: `--help`. Python's `waku --help`
## is an unknown command (usage text, exit 1); this port answers the flag
## with exit 0 and the command list, declared in `src/waku.nim`'s header.
## That pin asserts the port's OWN contract, and says so in its name.

import std/[algorithm, os, osproc, re, sequtils, sets, streams, strtabs,
  strutils, times, unittest]

import ../src/dashboard
from ../src/mcp import sha256Hex

type
  Run = tuple[code: int, outText, errText: string]
    ## One finished child: its exit code plus both streams kept APART,
    ## because `chat` refuses on stderr and the gateways answer on stdout
    ## (a declared divergence, `src/waku.nim`'s `gatewayLog`).

const
  binaryName = "waku"

  provider = "anthropic"
    ## The one provider these pins run as: `blackboxEnv` pins it so a
    ## shell that exported something else cannot change what a child says.

  fixtureKey = "blackbox-fixture-key"
    ## A value with no privileges and no meaning anywhere. The pin that
    ## configures a row uses it to make "configured" true; it is never
    ## sent anywhere, because the commands pinned here refuse before any
    ## request is made.

  healthMessage = "401 unauthorized (black-box fixture)"
    ## The message the stored-ERROR fixture writes, pinned back out of
    ## `connections`' stdout: a store that lost its text on the way to
    ## the terminal would still exit 1, and nobody would notice.

  healthCheckedAt = "2026-10-02T00:00:00Z"
    ## Fixed so the `connections` line it renders is a constant the pin
    ## can name, rather than whatever time the test happened to run at.

  healthFixture = "{\"anthropic\": {\"state\": \"error\", \"message\": \"" &
    healthMessage & "\", \"checked_at\": \"" & healthCheckedAt & "\"}}"
    ## `connections_health.json` as the port writes it: the shape
    ## `parseHealthStatus` reads (`state`, `message`, `checked_at`).
    ## Written into a temp home, never into a real one.

  credentialVars = [
    "WAKU_API_KEY", "ANTHROPIC_API_KEY",
    "TELEGRAM_BOT_TOKEN", "DISCORD_BOT_TOKEN",
    "WHATSAPP_TOKEN", "WHATSAPP_PHONE_NUMBER_ID",
    "WHATSAPP_VERIFY_TOKEN", "WHATSAPP_APP_SECRET",
    "WAKU_STT_COMMAND", "WAKU_MIC_COMMAND", "WAKU_TTS_COMMAND",
    "WAKU_GH_TOOL", "WAKU_GH_REPO"
  ]
    ## Every variable a command pinned below reads to decide whether it
    ## can run. Each one goes into the child's env as EMPTY, so "no
    ## credential" is what the child sees whether or not the developer
    ## who ran `nimble test` has a key exported.

proc packageDir(): string =
  ## The `nim/` folder, from this file's own path and never from the
  ## working directory. `parentDir` comes first on purpose:
  ## `normalizedPath` pops whatever component precedes a `..`, filename
  ## included (the note in `tests/test_embed.nim`).
  normalizedPath(currentSourcePath().parentDir / "..")

proc repoRoot(): string =
  ## The checkout root, anchored the same way. Only `evals/` is read
  ## through it, and read-only.
  normalizedPath(currentSourcePath().parentDir / ".." / "..")

proc binaryPath(): string =
  ## The built binary, or `""` when this checkout has not built it yet.
  let path = packageDir() / binaryName
  if fileExists(path):
    path
  else:
    ""

proc contractPath(): string =
  ## The port's own route contract.
  repoRoot() / "data" / "dashboard_routes.json"

proc needBinary(): bool =
  ## Whether the process pins can run. When they cannot, this prints WHY
  ## and the caller skips — the pattern `tests/test_phase0c.nim:89` and
  ## `tests/test_embed.nim:96` already use. It is a proc because
  ## `unittest.skip` only binds inside a `test` block.
  result = binaryPath().len > 0
  if not result:
    echo "SKIP: no binary at " & (packageDir() / binaryName) &
      " — build it with `nimble build` and these pins run"

proc tmpHome(name: string): string =
  ## A path under the system temp dir for one child's `WAKU_HOME`. It
  ## does NOT exist yet: the `chat` pin's whole point is that a refusal
  ## creates nothing. Pid and time keep two runs, or two tests, from
  ## landing on the same directory.
  getTempDir() / ("waku-blackbox-" & name & "-" & $getCurrentProcessId() &
    "-" & $epochTime())

proc discardHome(path: string) =
  ## Remove a temp home this suite created. Scoped on purpose: only a
  ## path `tmpHome` handed out is ever passed here, never a home a person
  ## owns.
  if dirExists(path):
    removeDir(path)

proc treeSnapshot(home: string, omitRel: string = ""): seq[string] =
  ## Every regular file under `home` as `relative-path=content`, sorted.
  ## `omitRel` excludes the one file whose transition a pin expects; any
  ## other added, removed or edited file still changes the snapshot.
  for path in walkDirRec(home):
    if not fileExists(path):
      continue
    let rel = relativePath(path, home)
    if rel == omitRel:
      continue
    result.add(rel & "=" & readFile(path))
  result.sort()

proc blackboxEnv(): StringTableRef =
  ## The environment every child in this suite sees — this table, not
  ## the developer's shell (see the header, rule 2). `PATH` is carried
  ## over because the child may spawn a tool of its own; the binary
  ## itself is started by absolute path.
  result = newStringTable(mode = modeCaseSensitive)
  result["PATH"] = getEnv("PATH", "/usr/bin:/bin")
  result["WAKU_PROVIDER"] = provider
  for name in credentialVars:
    result[name] = ""

proc runBinaryIn(cwd: string, args: seq[string], home: string,
                 extra: seq[tuple[key, value: string]] = @[]): Run =
  ## One child: this binary, `args`, the environment above, and `cwd` as
  ## the working directory. The sibling below pins `nim/`; the T4c-2
  ## regression pins need a directory the checkout does NOT reach, because
  ## what they watch is the binary run away from its registry.
  let env = blackboxEnv()
  env["WAKU_HOME"] = home
  for pair in extra:
    env[pair.key] = pair.value
  # `options = {}` on purpose: osproc's default merges stderr into
  # stdout, and one of these pins is exactly "the refusal is on stderr".
  let child = startProcess(binaryPath(), cwd, args, env, options = {})
  # The child's stdin is a pipe this suite never writes to, so it is
  # closed here: a command that reached a prompt would then see EOF and
  # exit instead of hanging the whole suite on a read.
  inputStream(child).close()
  # Both pipes are read to EOF before the wait, and what is pinned here
  # are refusals and short lists — hundreds of bytes, far below a pipe
  # buffer, so neither stream can fill while the other is being read.
  result.outText = outputStream(child).readAll()
  result.errText = errorStream(child).readAll()
  result.code = child.waitForExit()
  child.close()

proc runBinary(args: seq[string], home: string,
               extra: seq[tuple[key, value: string]] = @[]): Run =
  ## The same child from `nim/` (header, rule 3), which is the working
  ## directory every pin below but the two T4c-2 ones needs: it is where
  ## `nimble build` leaves the binary and where `findProvidersToml`'s
  ## `../data/providers.toml` candidate reaches the checkout. Callers
  ## guard with `needBinary`: with no binary, `startProcess` raises
  ## instead of quietly pinning nothing.
  runBinaryIn(packageDir(), args, home, extra)

proc registryFreeDir(name: string): string =
  ## A temp directory with no connections registry reachable from it — the
  ## fixture the two T4c-2 pins need. It is only a fixture if every place
  ## `findIntegrationsToml` looks is empty, so the four candidates are
  ## checked here: a pin that ran where the registry WAS reachable would
  ## prove nothing about a binary shipped without it.
  ##
  ## The PROVIDER registry is deliberately copied in. Both commands guard
  ## their provider registry first, so a fixture missing both would stop
  ## there and the pin would never reach the guard it is about — measured:
  ## `connections` answered "providers.toml not found" and the assertion on
  ## `integrations.toml` failed for the right reason about the wrong file.
  result = tmpHome("no-registry-" & name)
  createDir(result / "data")
  copyFile(packageDir() / ".." / "data" / "providers.toml",
           result / "data" / "providers.toml")
  assert fileExists(result / "data" / "providers.toml"),
    "the fixture needs the provider registry it copies in"
  for candidate in ["data/integrations.toml", "../data/integrations.toml",
                    "../../data/integrations.toml"]:
    assert not fileExists(result / candidate),
      "the fixture dir reaches " & (result / candidate)
  let besideBin = packageDir() / "integrations.toml"
  assert not fileExists(besideBin), "a registry sits beside the binary: " &
    besideBin

proc declaredNimbleVersion(manifest: string): string =
  ## The `version = "..."` a nimble manifest declares, read the way nimble
  ## reads it (the first `version` key, quoted) — the same reading as
  ## `tests/test_version.nim`, so the two suites cannot disagree about
  ## what the manifest says.
  for line in manifest.splitLines():
    let text = line.strip()
    if not text.startsWith("version"):
      continue
    let first = text.find('"')
    let last = text.rfind('"')
    if first < 0 or last <= first:
      return ""
    return text[first + 1 ..< last]
  return ""

# ── the Python pins, read as text ──────────────────────────────────
#
# The contract lives in `data/dashboard_routes.json` with literal
# `pinned_get` / `pinned_post` arrays. No Python is read here.

import std/json

proc contractRoutes(): tuple[gets: HashSet[string], posts: HashSet[string]] =
  ## The port's own route contract, or empty sets when unreadable.
  ## Callers assert non-empty, so a missing contract fails, never skips.
  let path = contractPath()
  if not fileExists(path):
    return (initHashSet[string](), initHashSet[string]())
  var doc: JsonNode
  try:
    doc = parseJson(readFile(path))
  except JsonParsingError, IOError:
    return (initHashSet[string](), initHashSet[string]())
  var gets = initHashSet[string]()
  var posts = initHashSet[string]()
  if doc.kind == JObject:
    if doc.hasKey("pinned_get") and doc["pinned_get"].kind == JArray:
      for n in doc["pinned_get"]:
        if n.kind == JString:
          gets.incl n.getStr()
    if doc.hasKey("pinned_post") and doc["pinned_post"].kind == JArray:
      for n in doc["pinned_post"]:
        if n.kind == JString:
          posts.incl n.getStr()
  return (gets, posts)

suite "phase 9c black-box process pins":
  test "--version prints the version the manifest declares":
    if not needBinary():
      skip()
    else:
      let manifest = packageDir() / "waku.nimble"
      let run = runBinary(@["--version"], tmpHome("version"))
      assert run.code == 0, "exit " & $run.code
      assert run.errText == "", "stderr: " & run.errText
      # Against the FILE, not against `src/waku.nim`'s const: a binary
      # built from an older manifest still prints its own (older) number,
      # and only the file on disk says what is current.
      assert re.match(run.outText.strip, re"^\d+\.\d+\.\d+$"),
        "not a release number: " & run.outText
      assert run.outText.strip == declaredNimbleVersion(readFile(manifest)),
        "binary says " & run.outText.strip & ", " & manifest & " declares " &
        declaredNimbleVersion(readFile(manifest))

  test "an unknown command prints the usage text and exits 1":
    if not needBinary():
      skip()
    else:
      let run = runBinary(@["not-a-command"], tmpHome("bogus"))
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert "Usage: waku <command>" in run.outText, run.outText
      # The command list, not just the header: a usage block that lost
      # its rows would still carry the line above.
      assert "connections" in run.outText and "telegram" in run.outText,
        run.outText
      assert "capability-request" in run.outText, run.outText

  test "--help exits 0 with the command list (a declared divergence)":
    if not needBinary():
      skip()
    else:
      # Python has no `--help`: there it is an unknown command, usage and
      # exit 1. The port answers the flag like a Unix tool would, which
      # `src/waku.nim`'s header declares. This is the one pin that asserts
      # the port's OWN contract instead of Python's.
      let run = runBinary(@["--help"], tmpHome("help"))
      assert run.code == 0, "exit " & $run.code & ", stdout: " & run.outText
      assert "Usage: waku <command>" in run.outText, run.outText
      assert "  capability-request\n" in run.outText, run.outText
      assert "  waku capability-request list|show <request-id>|reject <request-id>|check <request-id>|publish <request-id>|reconcile <request-id>|resolve <request-id>\n" in run.outText,
        run.outText
      assert "Run 'waku --version' for the port version." in run.outText,
        run.outText

  test "--help works with no connection registry (T4c-2 regression)":
    if not needBinary():
      skip()
    else:
      # The regression: `INTEGRATIONS` became a module-level `let` built by
      # `loadIntegrations`, so an unreachable registry raised during module
      # initialization — before `main` — and EVERY command died, `--help`
      # included. A shipped binary has no checkout beside it and `--help`
      # must not depend on a data file. The temp cwd is the shipped shape.
      let cwd = registryFreeDir("help")
      let run = runBinaryIn(cwd, @["--help"], tmpHome("help-noregistry"))
      assert run.code == 0, "exit " & $run.code & ", stderr: " & run.errText
      assert "Usage: waku <command>" in run.outText, run.outText
      assert run.errText == "", "stderr: " & run.errText
      discardHome(cwd)

  test "connections with no registry exits 1 naming integrations.toml":
    if not needBinary():
      skip()
    else:
      # What must still refuse, and refuse the way `providers.toml` does:
      # one stderr line naming the file a person has to put back, and no
      # half-rendered listing on stdout.
      let cwd = registryFreeDir("connections")
      let run = runBinaryIn(cwd, @["connections"],
                            tmpHome("connections-noregistry"))
      assert run.code == 1, "exit " & $run.code & ", stderr: " & run.errText
      assert run.outText == "", "a listing was rendered anyway: " & run.outText
      assert "integrations.toml" in run.errText, run.errText
      assert run.errText.strip.count('\n') == 0,
        "the refusal is not one line: " & run.errText
      discardHome(cwd)

  test "mcp in an empty home prints Python's sentence, character for character":
    if not needBinary():
      skip()
    else:
      let home = tmpHome("mcp")
      # `mcp_cli.py:94-96`, the line the Python CLI prints when there is
      # no `mcp.json`. The home is inside the sentence, so a home read
      # from anywhere but `WAKU_HOME` changes the answer.
      let expected = "No MCP servers configured. See docs/integrations.md, " &
        "or write " & (home / "mcp.json")
      let run = runBinary(@["mcp"], home)
      assert run.code == 0, "exit " & $run.code & ", stdout: " & run.outText
      assert run.errText == "", "stderr: " & run.errText
      assert run.outText.strip == expected, "got: " & run.outText.strip &
        "\nwant: " & expected

  test "connections from the checkout exits 0 on a fresh health store":
    if not needBinary():
      skip()
    else:
      # This is the pin that needs the working directory: `nim/` is one
      # level under the checkout, so `findProvidersToml`'s
      # `../data/providers.toml` candidate finds the real registry. A
      # missing registry is an honest exit 1, which the next pin's
      # registry-not-found guard also rules out.
      let run = runBinary(@["connections"], tmpHome("connections-fresh"))
      assert "providers.toml not found" notin run.outText,
        "the registry was not reachable from nim/: " & run.outText
      assert run.code == 0, "exit " & $run.code & ", stdout: " & run.outText
      assert "Anthropic" in run.outText, run.outText
      assert "not configured" in run.outText, run.outText

  test "connections with a stored ERROR on a configured row exits 1":
    if not needBinary():
      skip()
    else:
      # The exit rule from `connectionsFailed`: an ERROR row only fails
      # the command when its own fields are configured. Both halves are
      # needed, so this pin writes the health file AND sets the key.
      let home = tmpHome("connections-error")
      createDir(home)
      writeFile(home / "connections_health.json", healthFixture)
      let run = runBinary(@["connections"], home,
                          extra = @[("ANTHROPIC_API_KEY", fixtureKey)])
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert "error · " & healthMessage in run.outText, run.outText
      assert "checked " & healthCheckedAt in run.outText, run.outText
      discardHome(home)

  test "chat without a key exits 1 on stderr and builds no home":
    if not needBinary():
      skip()
    else:
      # `home` deliberately does not exist. `buildCliApp` builds the
      # client before it opens the state db, so the refusal must leave a
      # person with no half-made Waku directory.
      let home = tmpHome("chat")
      let run = runBinary(@["chat"], home)
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert run.outText == "", "the refusal is not on stderr: " & run.outText
      assert run.errText.startsWith("No API key for provider '" & provider &
        "'."), run.errText
      assert "ANTHROPIC_API_KEY" in run.errText, run.errText
      assert not dirExists(home), "the refusal created " & home

  test "telegram without a token names TELEGRAM_BOT_TOKEN and exits 1":
    if not needBinary():
      skip()
    else:
      # `telegram.py::main`'s SystemExit, verbatim — and on stdout: the
      # port's gateways log their refusals to the same mirror as their
      # banners (the divergence `gatewayLog` documents).
      let run = runBinary(@["telegram"], tmpHome("telegram"))
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert run.errText == "", "stderr: " & run.errText
      assert run.outText.strip == "Set TELEGRAM_BOT_TOKEN in .env " &
        "(message @BotFather to create a bot).", run.outText

  test "discord without a token names DISCORD_BOT_TOKEN and exits 1":
    if not needBinary():
      skip()
    else:
      let run = runBinary(@["discord"], tmpHome("discord"))
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert run.errText == "", "stderr: " & run.errText
      assert run.outText.strip == "Set DISCORD_BOT_TOKEN in .env " &
        "(create a bot in the Discord Developer Portal).", run.outText

  test "whatsapp reports the FIRST missing credential, in Python's order":
    if not needBinary():
      skip()
    else:
      # Python checks the four one by one and exits on the first gap
      # (`whatsapp.py::main`). Setting the last three and leaving the
      # first empty is what makes this an ORDER pin: a port that checked
      # them in another order, or listed all four, fails here.
      let run = runBinary(@["whatsapp"], tmpHome("whatsapp"), extra = @[
        ("WHATSAPP_PHONE_NUMBER_ID", fixtureKey),
        ("WHATSAPP_VERIFY_TOKEN", fixtureKey),
        ("WHATSAPP_APP_SECRET", fixtureKey)])
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert "WHATSAPP_TOKEN" in run.outText, run.outText
      assert "WHATSAPP_PHONE_NUMBER_ID" notin run.outText, run.outText
      assert "WHATSAPP_VERIFY_TOKEN" notin run.outText, run.outText
      assert "WHATSAPP_APP_SECRET" notin run.outText, run.outText

  test "voice without a key refuses before it listens":
    if not needBinary():
      skip()
    else:
      # The port has no `sounddevice`, and its own pre-flight is the three
      # external commands — but the dispatch builds the agent FIRST, so a
      # keyless run stops there, and that is what a person sees. The
      # engine lines are pinned by `tests/test_voice.nim`, which needs no
      # binary.
      let run = runBinary(@["voice"], tmpHome("voice"))
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert run.outText.contains("No API key for provider '" & provider &
        "'."), run.outText

  test "a blank variable in the child env stays set (config.nim:152 needs it)":
    # The precondition every refusal pin above rests on: an EMPTY entry in
    # the env table reaches the child as a variable that is SET, so
    # `loadDotenvFile`'s `not existsEnv(key)` skips it and a checkout
    # `.env` cannot hand this suite a real key. `env` is the witness that
    # prints what the child was given; an absent variable does not appear
    # there at all, which is also how the second half shows the table
    # REPLACES the inherited environment instead of adding to it.
    let witness = findExe("env")
    if witness.len == 0:
      echo "SKIP: no `env` binary to show what a child was given"
      skip()
    else:
      let child = startProcess(witness, packageDir(), @[], blackboxEnv(),
                               options = {})
      inputStream(child).close()
      let seen = outputStream(child).readAll()
      discard child.waitForExit()
      child.close()
      assert "ANTHROPIC_API_KEY=" in seen, seen
      assert "WAKU_PROVIDER=" & provider in seen, seen
      assert "OPENROUTER_API_KEY" notin seen, seen

  test "capability-request list, show and reject over the real binary":
    if not needBinary():
      skip()
    else:
      let home = tmpHome("capability-request")
      let id = "cr_0000000000000001"
      let missingId = "cr_0000000000000099"
      let rel = "capability-requests/" & id & ".json"
      let path = home / rel
      let body = "<!-- waku-capability-request: " & id &
        " -->\n\nBody line.\n"
      createDir(home / "capability-requests")
      var doc = newJObject()
      doc["schema_version"] = %1
      doc["request_id"] = %id
      doc["fingerprint"] = %"fixture-fingerprint"
      doc["state"] = %"draft"
      doc["title"] = %"Add RSS"
      doc["goal"] = %"Read RSS feeds"
      doc["missing_capability"] = %"RSS reader"
      doc["expected_outcome"] = %"Waku lists feed entries"
      doc["attempted_tools"] = newJArray()
      doc["acceptance_criteria"] = newJArray()
      doc["footprint_rung"] = %""
      doc["target_repo"] = %"o/r"
      doc["issue_body"] = %body
      doc["created_at"] = %"2000-01-01T00:00:00Z"
      doc["updated_at"] = %"2000-01-01T00:00:00Z"
      doc["dedupe"] = newJNull()
      doc["publication"] = newJNull()
      writeFile(path, pretty(doc, 2) & "\n")
      writeFile(home / "unrelated.txt", "keep me\n")
      let before = treeSnapshot(home)
      let beforeOthers = treeSnapshot(home, rel)

      let listed = runBinary(@["capability-request", "list"], home)
      assert listed.code == 0, "exit " & $listed.code & ", stderr: " &
        listed.errText
      assert listed.outText == id & "  draft  Add RSS  o/r\n",
        listed.outText
      assert listed.errText == "", listed.errText
      assert treeSnapshot(home) == before

      let shown = runBinary(@["capability-request", "show", id], home)
      assert shown.code == 0, "exit " & $shown.code & ", stderr: " &
        shown.errText
      assert shown.outText == "Request: " & id &
        "\nState: draft\nTarget: o/r\nTitle: Add RSS\n\n" & body,
        shown.outText
      assert shown.errText == "", shown.errText
      assert treeSnapshot(home) == before

      let rejected = runBinary(@["capability-request", "reject", id], home)
      assert rejected.code == 0, "exit " & $rejected.code & ", stderr: " &
        rejected.errText
      assert rejected.outText == "Rejected " & id & ".\n", rejected.outText
      assert rejected.errText == "", rejected.errText
      let afterReject = treeSnapshot(home)
      let stored = parseJson(readFile(path))
      assert stored["state"].getStr() == "rejected"
      assert stored["title"].getStr() == "Add RSS"
      assert stored["goal"].getStr() == "Read RSS feeds"
      assert stored["issue_body"].getStr() == body
      assert stored["created_at"].getStr() == "2000-01-01T00:00:00Z"
      assert stored["updated_at"].getStr() != "2000-01-01T00:00:00Z"
      assert treeSnapshot(home, rel) == beforeOthers,
        "reject touched a file other than the request"
      assert afterReject.len == before.len
      assert afterReject != before

      let again = runBinary(@["capability-request", "reject", id], home)
      assert again.code == 0, "exit " & $again.code & ", stderr: " &
        again.errText
      assert again.outText == "Capability request '" & id &
        "' is already rejected.\n", again.outText
      assert again.errText == "", again.errText
      assert treeSnapshot(home) == afterReject

      let relisted = runBinary(@["capability-request", "list"], home)
      assert relisted.code == 0, "exit " & $relisted.code & ", stderr: " &
        relisted.errText
      assert relisted.outText == id & "  rejected  Add RSS  o/r\n",
        relisted.outText
      assert relisted.errText == "", relisted.errText
      assert treeSnapshot(home) == afterReject

      let unknown = runBinary(@["capability-request", "show", missingId],
        home)
      assert unknown.code == 1, "exit " & $unknown.code
      assert unknown.outText == "", unknown.outText
      assert unknown.errText == "Capability request '" & missingId &
        "' was not found. Nothing was saved.\n", unknown.errText
      assert treeSnapshot(home) == afterReject
      discardHome(home)

  test "capability-request check refuses when GitHub is disabled":
    if not needBinary():
      skip()
    else:
      let home = tmpHome("capability-check-disabled")
      let id = "cr_0000000000000001"
      let path = home / "capability-requests" / (id & ".json")
      createDir(home / "capability-requests")
      var doc = newJObject()
      doc["schema_version"] = %1
      doc["request_id"] = %id
      doc["fingerprint"] = %"fixture-fingerprint"
      doc["state"] = %"draft"
      doc["title"] = %"Add RSS"
      doc["goal"] = %"Read RSS feeds"
      doc["missing_capability"] = %"RSS reader"
      doc["expected_outcome"] = %"Waku lists feed entries"
      doc["attempted_tools"] = newJArray()
      doc["acceptance_criteria"] = newJArray()
      doc["footprint_rung"] = %""
      doc["target_repo"] = %"o/r"
      doc["issue_body"] = %"Body.\n"
      doc["created_at"] = %"2000-01-01T00:00:00Z"
      doc["updated_at"] = %"2000-01-01T00:00:00Z"
      doc["dedupe"] = newJNull()
      doc["publication"] = newJNull()
      writeFile(path, pretty(doc, 2) & "\n")
      let beforeHash = sha256Hex(readFile(path))
      let before = treeSnapshot(home)
      let run = runBinary(@["capability-request", "check", id], home)
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert run.outText == "", run.outText
      assert run.errText == "Duplicate check unavailable: GitHub tool is " &
        "disabled (set WAKU_GH_TOOL=1 to enable it). Nothing was saved.\n",
        run.errText
      assert sha256Hex(readFile(path)) == beforeHash
      assert treeSnapshot(home) == before
      discardHome(home)

  test "capability-request publish refuses when GitHub is disabled":
    if not needBinary():
      skip()
    else:
      let home = tmpHome("capability-publish-disabled")
      let id = "cr_0000000000000001"
      let path = home / "capability-requests" / (id & ".json")
      createDir(home / "capability-requests")
      var doc = newJObject()
      doc["schema_version"] = %1
      doc["request_id"] = %id
      doc["fingerprint"] = %"fixture-fingerprint"
      doc["state"] = %"checked"
      doc["title"] = %"Add RSS"
      doc["goal"] = %"Read RSS feeds"
      doc["missing_capability"] = %"RSS reader"
      doc["expected_outcome"] = %"Waku lists feed entries"
      doc["attempted_tools"] = newJArray()
      doc["acceptance_criteria"] = newJArray()
      doc["footprint_rung"] = %""
      doc["target_repo"] = %"o/r"
      doc["issue_body"] = %"Body.\n"
      doc["created_at"] = %"2000-01-01T00:00:00Z"
      doc["updated_at"] = %"2000-01-01T00:00:00Z"
      doc["dedupe"] = %*{"verdict": "new", "candidates": []}
      doc["publication"] = newJNull()
      writeFile(path, pretty(doc, 2) & "\n")
      let before = treeSnapshot(home)
      let run = runBinary(@["capability-request", "publish", id], home)
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert run.outText == "", run.outText
      assert run.errText == "Publication unavailable: GitHub tool is " &
        "disabled (set WAKU_GH_TOOL=1 to enable it). Nothing was saved.\n",
        run.errText
      assert treeSnapshot(home) == before
      discardHome(home)

  test "capability-request publish refuses non-interactive stdin":
    if not needBinary():
      skip()
    else:
      let home = tmpHome("capability-publish-notty")
      let id = "cr_0000000000000001"
      let path = home / "capability-requests" / (id & ".json")
      createDir(home / "capability-requests")
      var doc = newJObject()
      doc["schema_version"] = %1
      doc["request_id"] = %id
      doc["fingerprint"] = %"fixture-fingerprint"
      doc["state"] = %"checked"
      doc["title"] = %"Add RSS"
      doc["goal"] = %"Read RSS feeds"
      doc["missing_capability"] = %"RSS reader"
      doc["expected_outcome"] = %"Waku lists feed entries"
      doc["attempted_tools"] = newJArray()
      doc["acceptance_criteria"] = newJArray()
      doc["footprint_rung"] = %""
      doc["target_repo"] = %"o/r"
      doc["issue_body"] = %"Body.\n"
      doc["created_at"] = %"2000-01-01T00:00:00Z"
      doc["updated_at"] = %"2000-01-01T00:00:00Z"
      doc["dedupe"] = %*{"verdict": "new", "candidates": []}
      doc["publication"] = newJNull()
      writeFile(path, pretty(doc, 2) & "\n")
      let before = treeSnapshot(home)
      let run = runBinary(@["capability-request", "publish", id], home,
        extra = @[("WAKU_GH_TOOL", "1")])
      assert run.code == 1, "exit " & $run.code & ", stdout: " & run.outText
      assert run.outText == "", run.outText
      assert run.errText == "Publication requires an interactive terminal. " &
        "Nothing was sent.\n", run.errText
      assert treeSnapshot(home) == before
      discardHome(home)

suite "phase 9c pinned-surface divergence":
  test "the mirrored GET set matches the contract":
    # No binary needed: the divergence is between the dashboard and the
    # port's own contract, and a missing binary must not hide it.
    let (gets, _) = contractRoutes()
    assert gets.len > 0, "missing contract: " & contractPath()
    let mine = toHashSet(pythonPinnedGet)
    assert mine == gets, "only in src/dashboard/actions.nim: " &
      $(sorted(toSeq(mine - gets))) &
      "\nonly in data/dashboard_routes.json: " &
      $(sorted(toSeq(gets - mine)))

  test "the mirrored POST set matches the contract":
    let (_, posts) = contractRoutes()
    assert posts.len > 0, "missing contract: " & contractPath()
    let mine = toHashSet(pythonPinnedPost)
    assert mine == posts, "only in src/dashboard/actions.nim: " &
      $(sorted(toSeq(mine - posts))) &
      "\nonly in data/dashboard_routes.json: " &
      $(sorted(toSeq(posts - mine)))

  test "the contract holds only paths":
    # Guard against a reader that finds nothing: an empty contract
    # fails here instead of letting the two pins above compare two
    # empty sets and pass in silence.
    let (gets, posts) = contractRoutes()
    assert gets.len > 0 and posts.len > 0,
      "missing contract: " & contractPath()
    for route in gets + posts:
      assert route.startsWith("/") and route.len > 1, route