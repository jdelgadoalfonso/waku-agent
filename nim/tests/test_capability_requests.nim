## `capability_request` Phase 1 tests: the atomic local draft store, the
## tagged draft tool, idempotency, revisions, rejection and honest failures.
## Offline only: every side effect rides an injected seam or a temp home.

import std/algorithm
import std/json
import std/os
import std/strutils
import std/unittest

import ../src/capability_requests
import ../src/tools

const
  id1 = "cr_0000000000000001"
  id2 = "cr_0000000000000002"
  id3 = "cr_0000000000000003"
  defaultRepo = "ShenSeanChen/waku-agent"

proc freshHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc jsonFiles(home: string): seq[string] =
  let dir = home / "capability-requests"
  if dirExists(dir):
    for f in walkFiles(dir / "*.json"):
      result.add(f)
  result.sort()

proc rawFile(home, requestId: string): string =
  readFile(home / "capability-requests" / (requestId & ".json"))

proc parseFile(home, requestId: string): JsonNode =
  parseJson(rawFile(home, requestId))

proc writeDocFile(home, requestId: string, doc: JsonNode) =
  createDir(home / "capability-requests")
  writeFile(home / "capability-requests" / (requestId & ".json"),
    pretty(doc, 2) & "\n")

proc draftArgs(overrides: JsonNode = nil): JsonNode =
  result = %*{
    "action": "draft",
    "title": "Spotify playlist playback",
    "goal": "Play my Spotify focus playlist",
    "missing_capability": "Spotify playback control",
    "expected_outcome": "Waku starts the named playlist on request",
    "attempted_tools": @["search_web", "run_command: missing"],
    "acceptance_criteria": @["Starts the requested playlist",
      "Reports when Spotify is not connected"],
    "footprint_rung": "tool behind an optional extra",
    "target_repo": "o/r"
  }
  if not overrides.isNil:
    for key, value in overrides:
      result[key] = value

proc withSeams(home, configuredRepo: string,
    idGen: CapabilityRequestIdGen = nil,
    clock: CapabilityRequestClock = nil,
    write: CapabilityRequestWrite = nil): Tool =
  makeCapabilityRequestTool(home, configuredRepo,
    CapabilityRequestSeams(newId: idGen, now: clock, write: write))

suite "capability_request draft store":
  test "a draft writes one atomic JSON document and deterministic issue body":
    let home = freshHome("waku-cap-req-draft")
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let clock: CapabilityRequestClock =
      proc(): string {.closure.} = "2026-12-22T10:00:00Z"
    let tool = withSeams(home, "", idGen, clock)
    let text = tool.fn(draftArgs())
    let path = home / "capability-requests" / (id1 & ".json")
    assert text == "Drafted capability request " & id1 & " at " & path &
      " (target o/r). Nothing was sent."
    assert jsonFiles(home) == @[path]
    let raw = readFile(path)
    assert raw.endsWith("\n")
    let doc = parseJson(raw)
    assert doc["schema_version"].getInt() == 1
    assert doc["request_id"].getStr() == id1
    assert doc["fingerprint"].getStr() ==
      "4ff4a581c5cfee86300b8017cff73363d65d6a0d073b512795e9900d893148d0"
    assert doc["state"].getStr() == "draft"
    assert doc["title"].getStr() == "Spotify playlist playback"
    assert doc["goal"].getStr() == "Play my Spotify focus playlist"
    assert doc["missing_capability"].getStr() == "Spotify playback control"
    assert doc["expected_outcome"].getStr() ==
      "Waku starts the named playlist on request"
    assert doc["attempted_tools"].len == 2
    assert doc["attempted_tools"][0].getStr() == "search_web"
    assert doc["attempted_tools"][1].getStr() == "run_command: missing"
    assert doc["acceptance_criteria"].len == 2
    assert doc["acceptance_criteria"][0].getStr() ==
      "Starts the requested playlist"
    assert doc["acceptance_criteria"][1].getStr() ==
      "Reports when Spotify is not connected"
    assert doc["footprint_rung"].getStr() == "tool behind an optional extra"
    assert doc["target_repo"].getStr() == "o/r"
    assert doc["created_at"].getStr() == "2026-12-22T10:00:00Z"
    assert doc["updated_at"].getStr() == "2026-12-22T10:00:00Z"
    assert doc["dedupe"].kind == JNull
    assert doc["publication"].kind == JNull
    let expectedBody =
      "<!-- waku-capability-request: " & id1 & " -->\n\n" &
      "**What you're trying to do** — the goal, not the implementation. " &
      "What are you trying to get waku to do for you?\n\n" &
      "Play my Spotify focus playlist\n\n" &
      "**Missing capability** — the absent behavior, not a prescribed " &
      "implementation.\n\n" &
      "Spotify playback control\n\n" &
      "**Expected outcome** — an observable result that would satisfy " &
      "the request.\n\n" &
      "Waku starts the named playlist on request\n\n" &
      "**Attempted tools** — up to eight tools and their relevant outcomes.\n\n" &
      "- search_web\n- run_command: missing\n\n" &
      "**Acceptance criteria** — up to eight testable requirements.\n\n" &
      "- Starts the requested playlist\n" &
      "- Reports when Spotify is not connected\n\n" &
      "**Where it belongs on the [footprint ladder](../../CONTRIBUTING.md)** — " &
      "the model's suggested rung, not a maintainer decision.\n\n" &
      "tool behind an optional extra\n\n" &
      "**Who else needs this?**\n\nNot provided\n\n" &
      "**Would you want to build it?**\n\nNot provided\n"
    assert doc["issue_body"].getStr() == expectedBody
    removeDir(home)

  test "unanswered template questions render Not provided":
    let home = freshHome("waku-cap-req-minimal")
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let tool = withSeams(home, "", idGen)
    let text = tool.fn(%*{"action": "draft", "title": "Add RSS",
      "goal": "Read RSS feeds", "missing_capability": "RSS reader",
      "target_repo": "o/r"})
    assert "Nothing was sent." in text
    let doc = parseFile(home, id1)
    let body = doc["issue_body"].getStr()
    assert body.startsWith("<!-- waku-capability-request: " & id1 & " -->\n")
    assert body.count("Not provided") == 6
    assert doc["attempted_tools"].len == 0
    assert doc["acceptance_criteria"].len == 0
    assert doc["expected_outcome"].getStr() == ""
    assert doc["footprint_rung"].getStr() == ""
    assert doc["dedupe"].kind == JNull
    assert doc["publication"].kind == JNull
    removeDir(home)

  test "default ids are cr_ plus 16 lowercase hex and timestamps use UTC ISO":
    let home = freshHome("waku-cap-req-default-id")
    let tool = withSeams(home, "")
    let text = tool.fn(%*{"action": "draft", "title": "Add RSS",
      "goal": "Read RSS feeds", "missing_capability": "RSS reader",
      "target_repo": "o/r"})
    assert "Nothing was sent." in text
    let files = jsonFiles(home)
    assert files.len == 1
    let id = extractFilename(files[0])[0 ..< 19]
    assert id.len == 19
    assert id.startsWith("cr_")
    for c in id[3 .. ^1]:
      assert c in {'0' .. '9', 'a' .. 'f'}
    let doc = parseFile(home, id)
    let stamp = doc["created_at"].getStr()
    assert stamp.len == 20
    assert stamp.endsWith("Z")
    assert stamp[4] == '-' and stamp[7] == '-' and stamp[10] == 'T'
    assert stamp[13] == ':' and stamp[16] == ':'
    assert doc["updated_at"].getStr() == stamp
    removeDir(home)

  test "fingerprint normalization ignores ASCII case and whitespace":
    let home = freshHome("waku-cap-req-fingerprint")
    var ids = @[id1, id2, id3]
    var idCalls = 0
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
      result = ids[idCalls]
      inc idCalls
    let tool = withSeams(home, "", idGen)
    let first = tool.fn(%*{"action": "draft", "title": "Play",
      "goal": "  Play   Spotify ", "missing_capability": " Spotify\tControl ",
      "target_repo": "o/r"})
    assert first.startsWith("Drafted capability request " & id1)
    let before = rawFile(home, id1)
    let second = tool.fn(%*{"action": "draft", "title": "Different title",
      "goal": "play spotify", "missing_capability": "SPOTIFY   control",
      "target_repo": "O/R"})
    assert second == "Existing capability request " & id1 & " at " &
      (home / "capability-requests" / (id1 & ".json")) &
      " (state draft, target o/r). Nothing was sent."
    assert idCalls == 1
    assert rawFile(home, id1) == before
    assert jsonFiles(home).len == 1
    # A changed goal is a different fingerprint and creates a new request.
    let third = tool.fn(%*{"action": "draft", "title": "Play",
      "goal": "play spotify loud", "missing_capability": "spotify control",
      "target_repo": "o/r"})
    assert third.startsWith("Drafted capability request " & id2)
    assert parseFile(home, id1)["fingerprint"].getStr() !=
      parseFile(home, id2)["fingerprint"].getStr()
    # A changed target is also a different fingerprint.
    let fourth = tool.fn(%*{"action": "draft", "title": "Play",
      "goal": "play spotify", "missing_capability": "spotify control",
      "target_repo": "other/repo"})
    assert fourth.startsWith("Drafted capability request " & id3)
    assert idCalls == 3
    removeDir(home)

  test "repo precedence: explicit wins over settings over the default":
    let home1 = freshHome("waku-cap-req-repo-explicit")
    var idCalls = 0
    let gen1: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    let t1 = withSeams(home1, "cfg/repo", gen1)
    discard t1.fn(draftArgs(%*{"target_repo": "exp/repo"}))
    assert parseFile(home1, id1)["target_repo"].getStr() == "exp/repo"
    removeDir(home1)

    let home2 = freshHome("waku-cap-req-repo-settings")
    let gen2: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let t2 = withSeams(home2, "cfg/repo", gen2)
    discard t2.fn(draftArgs(%*{"target_repo": "   "}))
    assert parseFile(home2, id1)["target_repo"].getStr() == "cfg/repo"
    removeDir(home2)

    let home3 = freshHome("waku-cap-req-repo-default")
    let gen3: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let t3 = withSeams(home3, "  ", gen3)
    discard t3.fn(draftArgs(%*{"target_repo": ""}))
    assert parseFile(home3, id1)["target_repo"].getStr() == defaultRepo
    removeDir(home3)

  test "invalid input saves nothing and calls no write or id seam":
    let cases = @[
      (%*{"title": ""}, "Invalid title: must be 1-120 UTF-8 bytes and contain no newline. Nothing was saved."),
      (%*{"title": "line\nbreak"}, "Invalid title: must be 1-120 UTF-8 bytes and contain no newline. Nothing was saved."),
      (%*{"title": "line\rbreak"}, "Invalid title: must be 1-120 UTF-8 bytes and contain no newline. Nothing was saved."),
      (%*{"title": "a".repeat(121)}, "Invalid title: must be 1-120 UTF-8 bytes and contain no newline. Nothing was saved."),
      (%*{"goal": "   "}, "Invalid goal: must not be empty. Nothing was saved."),
      (%*{"missing_capability": ""}, "Invalid missing_capability: must not be empty. Nothing was saved."),
      (%*{"target_repo": "not a repo"}, "'not a repo' is not a valid repo — use the owner/name form, e.g. octocat/Hello-World. Nothing was saved."),
      (%*{"attempted_tools": "search_web"}, "Invalid attempted_tools: expected an array of at most 8 strings. Nothing was saved."),
      (%*{"attempted_tools": @["a", "b", "c", "d", "e", "f", "g", "h", "i"]}, "Invalid attempted_tools: expected an array of at most 8 strings. Nothing was saved."),
      (%*{"attempted_tools": %*["ok", 3]}, "Invalid attempted_tools: expected an array of at most 8 strings. Nothing was saved."),
      (%*{"acceptance_criteria": "tests"}, "Invalid acceptance_criteria: expected an array of at most 8 strings. Nothing was saved."),
      (%*{"acceptance_criteria": @["1", "2", "3", "4", "5", "6", "7", "8", "9"]}, "Invalid acceptance_criteria: expected an array of at most 8 strings. Nothing was saved.")
    ]
    for i, (overrides, expected) in cases:
      let home = freshHome("waku-cap-req-invalid-" & $i)
      var idCalls = 0
      var writeCalls = 0
      let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
        inc idCalls
        id1
      let write: CapabilityRequestWrite =
        proc(path, data: string) {.closure.} =
          inc writeCalls
          raise newException(IOError, "must not write")
      let tool = withSeams(home, "cfg/repo", idGen, nil, write)
      let text = tool.fn(draftArgs(overrides))
      assert text == expected, text
      assert idCalls == 0
      assert writeCalls == 0
      assert jsonFiles(home).len == 0
      assert not dirExists(home / "capability-requests")
      removeDir(home)

  test "title limit counts UTF-8 bytes":
    let home = freshHome("waku-cap-req-title-bytes")
    var idCalls = 0
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    let tool = withSeams(home, "", idGen)
    let tooLong = tool.fn(%*{"action": "draft", "title": "é".repeat(61),
      "goal": "Read RSS", "missing_capability": "RSS reader",
      "target_repo": "o/r"})
    assert tooLong == "Invalid title: must be 1-120 UTF-8 bytes and contain no newline. Nothing was saved."
    assert idCalls == 0
    assert jsonFiles(home).len == 0
    let ok = tool.fn(%*{"action": "draft", "title": "é".repeat(60),
      "goal": "Read RSS", "missing_capability": "RSS reader",
      "target_repo": "o/r"})
    assert ok.startsWith("Drafted capability request " & id1)
    assert idCalls == 1
    removeDir(home)

  test "eight list items are allowed, nine are refused":
    let home = freshHome("waku-cap-req-list-eight")
    var idCalls = 0
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    let tool = withSeams(home, "", idGen)
    let items = @["1", "2", "3", "4", "5", "6", "7", "8"]
    let text = tool.fn(draftArgs(%*{"attempted_tools": items,
      "acceptance_criteria": items}))
    assert text.startsWith("Drafted capability request " & id1)
    let doc = parseFile(home, id1)
    assert doc["attempted_tools"].len == 8
    assert doc["acceptance_criteria"].len == 8
    removeDir(home)

  test "oversized generated body is refused before any write":
    let home = freshHome("waku-cap-req-oversize")
    var idCalls = 0
    var writeCalls = 0
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    let write: CapabilityRequestWrite =
      proc(path, data: string) {.closure.} =
        inc writeCalls
        raise newException(IOError, "must not write")
    let tool = withSeams(home, "", idGen, nil, write)
    let text = tool.fn(draftArgs(%*{"goal": "x".repeat(9000)}))
    assert text.startsWith("Invalid capability request: generated issue_body is ")
    assert text.endsWith(" bytes, over the 8000-byte limit. Nothing was saved.")
    assert idCalls == 0
    assert writeCalls == 0
    assert jsonFiles(home).len == 0
    removeDir(home)

  test "invalid request id is refused before disk access":
    let home = freshHome("waku-cap-req-bad-id")
    var idCalls = 0
    var writeCalls = 0
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    let write: CapabilityRequestWrite =
      proc(path, data: string) {.closure.} =
        inc writeCalls
        raise newException(IOError, "must not write")
    let tool = withSeams(home, "", idGen, nil, write)
    let text = tool.fn(draftArgs(%*{"request_id": "../escape"}))
    assert text == "Invalid request_id '../escape': expected cr_ followed by 16 lowercase hex characters. Nothing was saved."
    assert idCalls == 0
    assert writeCalls == 0
    assert jsonFiles(home).len == 0
    # A valid-looking but missing id is not found, with no write.
    let missing = tool.fn(draftArgs(%*{"request_id": "cr_0000000000000099"}))
    assert missing == "Capability request 'cr_0000000000000099' was not found. Nothing was saved."
    assert writeCalls == 0
    removeDir(home)

  test "unknown actions and check are honest and write nothing":
    let home = freshHome("waku-cap-req-actions")
    var idCalls = 0
    var writeCalls = 0
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    let write: CapabilityRequestWrite =
      proc(path, data: string) {.closure.} =
        inc writeCalls
        raise newException(IOError, "must not write")
    let tool = withSeams(home, "", idGen, nil, write)
    assert tool.fn(%*{"action": "publish"}) ==
      "Unknown capability_request action 'publish'. Allowed actions: draft, check. Nothing was saved and nothing was sent."
    assert tool.fn(%*{}) ==
      "Unknown capability_request action ''. Allowed actions: draft, check. Nothing was saved and nothing was sent."
    assert tool.fn(%*{"action": "check", "request_id": id1}) ==
      "Capability request check is unavailable in Phase 1: duplicate search is not implemented yet. Nothing was sent."
    assert idCalls == 0
    assert writeCalls == 0
    assert jsonFiles(home).len == 0
    assert not dirExists(home / "capability-requests")
    removeDir(home)

  test "corrupt artifact makes an identical retry fail instead of minting":
    let home = freshHome("waku-cap-req-corrupt")
    var idCalls = 0
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      if idCalls == 1: id1 else: id2
    let tool = withSeams(home, "", idGen)
    discard tool.fn(draftArgs())
    let path = home / "capability-requests" / (id1 & ".json")
    writeFile(path, "{not json")
    let before = readFile(path)
    let text = tool.fn(draftArgs())
    assert text == "Could not scan capability requests at " & path &
      ": invalid JSON. Nothing was saved."
    assert idCalls == 1
    assert jsonFiles(home).len == 1
    assert readFile(path) == before
    removeDir(home)

  test "revision collision scan fails honestly on a corrupt artifact":
    let home = freshHome("waku-cap-req-corrupt-rev")
    var ids = @[id1, id2]
    var idCalls = 0
    let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
      result = ids[idCalls]
      inc idCalls
    let tool = withSeams(home, "", idGen)
    discard tool.fn(draftArgs())
    discard tool.fn(draftArgs(%*{"goal": "Read RSS feeds",
      "missing_capability": "RSS reader"}))
    let corruptPath = home / "capability-requests" / (id1 & ".json")
    writeFile(corruptPath, "{not json")
    let before = rawFile(home, id2)
    let text = tool.fn(draftArgs(%*{"request_id": id2,
      "goal": "Changed goal"}))
    assert text == "Could not scan capability requests at " & corruptPath &
      ": invalid JSON. Nothing was saved."
    assert rawFile(home, id2) == before
    assert jsonFiles(home).len == 2
    assert idCalls == 2
    removeDir(home)

  test "wrong-type identity arguments fail without writes or id calls":
    let cases = @[
      (%*{"request_id": 42},
        "Invalid request_id: expected a string. Nothing was saved."),
      (%*{"target_repo": 99},
        "Invalid target_repo: expected a string. Nothing was saved.")
    ]
    for i, (overrides, expected) in cases:
      let home = freshHome("waku-cap-req-wrongtype-" & $i)
      var idCalls = 0
      let idGen: CapabilityRequestIdGen = proc(): string {.closure.} =
        inc idCalls
        id1
      let tool = withSeams(home, "cfg/repo", idGen)
      let text = tool.fn(draftArgs(overrides))
      assert text == expected, text
      assert idCalls == 0
      assert jsonFiles(home).len == 0
      assert not dirExists(home / "capability-requests")
      removeDir(home)

  test "check leaves an existing draft byte-identical":
    let home = freshHome("waku-cap-req-check-existing")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let clock: CapabilityRequestClock =
      proc(): string {.closure.} = "2026-12-22T10:00:00Z"
    let draftTool = withSeams(home, "", gen, clock)
    discard draftTool.fn(draftArgs())
    let before = rawFile(home, id1)
    var writeCalls = 0
    let write: CapabilityRequestWrite =
      proc(path, data: string) {.closure.} =
        inc writeCalls
        raise newException(IOError, "must not write")
    let checkTool = withSeams(home, "", nil, nil, write)
    let text = checkTool.fn(%*{"action": "check", "request_id": id1})
    assert text == "Capability request check is unavailable in Phase 1: duplicate search is not implemented yet. Nothing was sent."
    assert rawFile(home, id1) == before
    assert writeCalls == 0
    assert jsonFiles(home).len == 1
    removeDir(home)

  test "write failures save nothing and leave old bytes intact":
    let home = freshHome("waku-cap-req-write-fail")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let write: CapabilityRequestWrite =
      proc(path, data: string) {.closure.} =
        raise newException(IOError, "disk full")
    let tool = withSeams(home, "", gen, nil, write)
    let path = home / "capability-requests" / (id1 & ".json")
    let text = tool.fn(draftArgs())
    assert text == "Could not save capability request at " & path &
      ": disk full. Nothing was saved and nothing was sent."
    assert not fileExists(path)
    assert jsonFiles(home).len == 0
    removeDir(home)

    # A real directory-creation failure: a regular file sits where the store
    # directory must be, so this fails even when tests run as root.
    let home2 = freshHome("waku-cap-req-not-a-dir")
    let blocking = home2 / "capability-requests"
    writeFile(blocking, "not a directory")
    let gen2: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let tool2 = withSeams(home2, "", gen2)
    let path2 = home2 / "capability-requests" / (id1 & ".json")
    let text2 = tool2.fn(draftArgs())
    assert text2.startsWith("Could not save capability request at " & path2 & ": ")
    assert text2.endsWith("Nothing was saved and nothing was sent.")
    assert readFile(blocking) == "not a directory"
    assert not fileExists(path2)
    removeDir(home2)

  test "revision failure leaves the existing draft byte-identical":
    let home = freshHome("waku-cap-req-rev-fail")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let clock: CapabilityRequestClock =
      proc(): string {.closure.} = "2026-12-22T10:00:00Z"
    let draftTool = withSeams(home, "", gen, clock)
    discard draftTool.fn(draftArgs())
    let before = rawFile(home, id1)
    let write: CapabilityRequestWrite =
      proc(path, data: string) {.closure.} =
        raise newException(IOError, "no space")
    let revTool = withSeams(home, "", nil, nil, write)
    let path = home / "capability-requests" / (id1 & ".json")
    let text = revTool.fn(draftArgs(%*{"request_id": id1,
      "goal": "Play a different playlist"}))
    assert text == "Could not save capability request at " & path &
      ": no space. Nothing was saved and nothing was sent."
    assert rawFile(home, id1) == before
    assert jsonFiles(home).len == 1
    removeDir(home)

  test "an invalid injected id or an id collision saves nothing":
    let home = freshHome("waku-cap-req-id-seam")
    let badGen: CapabilityRequestIdGen =
      proc(): string {.closure.} = "not-an-id"
    let badTool = withSeams(home, "", badGen)
    assert badTool.fn(draftArgs()) ==
      "Could not generate a valid capability request id. Nothing was saved."
    assert jsonFiles(home).len == 0
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let tool = withSeams(home, "", gen)
    discard tool.fn(draftArgs())
    let before = rawFile(home, id1)
    let collision = tool.fn(draftArgs(%*{"goal": "Read RSS feeds"}))
    assert collision == "Capability request id '" & id1 &
      "' already exists. Nothing was saved."
    assert rawFile(home, id1) == before
    assert jsonFiles(home).len == 1
    removeDir(home)

suite "capability_request revisions and states":
  test "revision in draft preserves id and created_at and resets state":
    let home = freshHome("waku-cap-req-rev-draft")
    var idCalls = 0
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    var clocks = @["2026-12-22T10:00:00Z", "2026-12-22T11:00:00Z"]
    var clockPos = 0
    let clock: CapabilityRequestClock = proc(): string {.closure.} =
      result = clocks[clockPos]
      inc clockPos
    let tool = withSeams(home, "", gen, clock)
    discard tool.fn(draftArgs())
    let text = tool.fn(draftArgs(%*{"request_id": id1,
      "title": "Spotify playback",
      "goal": "Play my Spotify focus playlist now",
      "missing_capability": "Spotify playback API",
      "target_repo": "new/repo"}))
    let path = home / "capability-requests" / (id1 & ".json")
    assert text == "Revised capability request " & id1 & " at " & path &
      " (target new/repo, state draft). Nothing was sent."
    let doc = parseFile(home, id1)
    assert doc["request_id"].getStr() == id1
    assert doc["created_at"].getStr() == "2026-12-22T10:00:00Z"
    assert doc["updated_at"].getStr() == "2026-12-22T11:00:00Z"
    assert doc["state"].getStr() == "draft"
    assert doc["title"].getStr() == "Spotify playback"
    assert doc["goal"].getStr() == "Play my Spotify focus playlist now"
    assert doc["missing_capability"].getStr() == "Spotify playback API"
    assert doc["target_repo"].getStr() == "new/repo"
    assert doc["fingerprint"].getStr() !=
      "4ff4a581c5cfee86300b8017cff73363d65d6a0d073b512795e9900d893148d0"
    assert doc["issue_body"].getStr().startsWith(
      "<!-- waku-capability-request: " & id1 & " -->")
    assert doc["dedupe"].kind == JNull
    assert doc["publication"].kind == JNull
    assert idCalls == 1
    assert jsonFiles(home).len == 1
    removeDir(home)

  test "revision in checked resets dedupe and publication":
    let home = freshHome("waku-cap-req-rev-checked")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let clock: CapabilityRequestClock =
      proc(): string {.closure.} = "2026-12-22T11:00:00Z"
    let tool = withSeams(home, "", gen, clock)
    discard tool.fn(draftArgs())
    var doc = parseFile(home, id1)
    doc["state"] = %"checked"
    doc["dedupe"] = %*{"verdict": "related", "content_hash": "abc"}
    doc["publication"] = %*{"url": "https://github.com/o/r/issues/1"}
    writeDocFile(home, id1, doc)
    let text = tool.fn(draftArgs(%*{"request_id": id1,
      "goal": "Play Spotify on demand"}))
    assert "Revised capability request " & id1 in text
    let updated = parseFile(home, id1)
    assert updated["state"].getStr() == "draft"
    assert updated["dedupe"].kind == JNull
    assert updated["publication"].kind == JNull
    assert updated["created_at"].getStr() == "2026-12-22T11:00:00Z"
    removeDir(home)

  test "revision refuses fingerprint collisions with another id":
    let home = freshHome("waku-cap-req-rev-collision")
    var ids = @[id1, id2]
    var pos = 0
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} =
      result = ids[pos]
      inc pos
    let tool = withSeams(home, "", gen)
    discard tool.fn(draftArgs())
    discard tool.fn(draftArgs(%*{"goal": "Read RSS feeds",
      "missing_capability": "RSS reader"}))
    let before1 = rawFile(home, id1)
    let before2 = rawFile(home, id2)
    let text = tool.fn(draftArgs(%*{"request_id": id2,
      "goal": "Play my Spotify focus playlist",
      "missing_capability": "Spotify playback control",
      "target_repo": "o/r"}))
    assert text == "Capability request fingerprint matches existing request '" &
      id1 & "'; refusing to overwrite it. Nothing was saved."
    assert rawFile(home, id1) == before1
    assert rawFile(home, id2) == before2
    removeDir(home)

  test "rejected, published and publish_unknown refuse revisions without writes":
    for state in ["rejected", "published", "publish_unknown"]:
      let home = freshHome("waku-cap-req-rev-" & state)
      let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
      let tool = withSeams(home, "", gen)
      discard tool.fn(draftArgs())
      var doc = parseFile(home, id1)
      doc["state"] = %state
      if state == "published":
        doc["publication"] = %*{"url": "https://github.com/o/r/issues/7"}
      writeDocFile(home, id1, doc)
      let before = rawFile(home, id1)
      let text = tool.fn(draftArgs(%*{"request_id": id1,
        "goal": "Changed goal"}))
      assert text == "Capability request '" & id1 & "' is in state '" &
        state & "' and cannot be revised. Nothing was saved."
      assert rawFile(home, id1) == before
      assert jsonFiles(home).len == 1
      removeDir(home)

  test "exact new calls matching rejected return the rejected artifact":
    let home = freshHome("waku-cap-req-existing-rejected")
    var idCalls = 0
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    let clock: CapabilityRequestClock =
      proc(): string {.closure.} = "2026-12-22T10:00:00Z"
    let tool = withSeams(home, "", gen, clock)
    discard tool.fn(draftArgs())
    let rejected = rejectCapabilityRequest(home, id1,
      CapabilityRequestSeams(now: proc(): string {.closure.} =
        "2026-12-22T10:30:00Z"))
    assert rejected.ok and rejected.changed
    let before = rawFile(home, id1)
    let text = tool.fn(draftArgs())
    let path = home / "capability-requests" / (id1 & ".json")
    assert text == "Existing capability request " & id1 & " at " & path &
      " (state rejected, target o/r). Nothing was sent."
    assert rawFile(home, id1) == before
    assert idCalls == 1
    assert jsonFiles(home).len == 1
    removeDir(home)

  test "exact new calls matching published return the recorded URL":
    let home = freshHome("waku-cap-req-existing-published")
    var idCalls = 0
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} =
      inc idCalls
      id1
    let tool = withSeams(home, "", gen)
    discard tool.fn(draftArgs())
    var doc = parseFile(home, id1)
    doc["state"] = %"published"
    doc["publication"] = %*{"url": "https://github.com/o/r/issues/42"}
    writeDocFile(home, id1, doc)
    let before = rawFile(home, id1)
    let text = tool.fn(draftArgs())
    let path = home / "capability-requests" / (id1 & ".json")
    assert text == "Capability request " & id1 & " at " & path &
      " is published: https://github.com/o/r/issues/42. Nothing was sent."
    assert rawFile(home, id1) == before
    assert idCalls == 1
    removeDir(home)

  test "published without a URL still returns the existing artifact":
    let home = freshHome("waku-cap-req-published-nourl")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let tool = withSeams(home, "", gen)
    discard tool.fn(draftArgs())
    var doc = parseFile(home, id1)
    doc["state"] = %"published"
    doc["publication"] = newJNull()
    writeDocFile(home, id1, doc)
    let before = rawFile(home, id1)
    let text = tool.fn(draftArgs())
    let path = home / "capability-requests" / (id1 & ".json")
    assert text == "Existing capability request " & id1 & " at " & path &
      " (state published, target o/r). Nothing was sent."
    assert rawFile(home, id1) == before
    removeDir(home)

  test "published with an issue_url returns that recorded URL":
    let home = freshHome("waku-cap-req-published-issueurl")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let tool = withSeams(home, "", gen)
    discard tool.fn(draftArgs())
    var doc = parseFile(home, id1)
    doc["state"] = %"published"
    doc["publication"] = %*{"issue_url": "https://github.com/o/r/issues/9"}
    writeDocFile(home, id1, doc)
    let before = rawFile(home, id1)
    let text = tool.fn(draftArgs())
    assert text.endsWith("is published: https://github.com/o/r/issues/9. Nothing was sent.")
    assert rawFile(home, id1) == before
    removeDir(home)

  test "exact new calls matching publish_unknown do not mutate it":
    let home = freshHome("waku-cap-req-existing-unknown")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let tool = withSeams(home, "", gen)
    discard tool.fn(draftArgs())
    var doc = parseFile(home, id1)
    doc["state"] = %"publish_unknown"
    writeDocFile(home, id1, doc)
    let before = rawFile(home, id1)
    let text = tool.fn(draftArgs())
    assert text.startsWith("Existing capability request " & id1)
    assert "state publish_unknown" in text
    assert "Nothing was sent." in text
    assert rawFile(home, id1) == before
    removeDir(home)

suite "store-level rejection for T3":
  test "draft becomes rejected once, then repeated reject is idempotent":
    let home = freshHome("waku-cap-req-reject")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let clock: CapabilityRequestClock =
      proc(): string {.closure.} = "2026-12-22T10:00:00Z"
    let tool = withSeams(home, "", gen, clock)
    discard tool.fn(draftArgs())
    let first = rejectCapabilityRequest(home, id1,
      CapabilityRequestSeams(now: proc(): string {.closure.} =
        "2026-12-22T10:30:00Z"))
    assert first.ok
    assert first.changed
    assert first.error == ""
    assert first.doc["state"].getStr() == "rejected"
    assert first.doc["created_at"].getStr() == "2026-12-22T10:00:00Z"
    assert first.doc["updated_at"].getStr() == "2026-12-22T10:30:00Z"
    let rejectedRaw = rawFile(home, id1)
    assert parseJson(rejectedRaw)["state"].getStr() == "rejected"
    assert parseJson(rejectedRaw)["title"].getStr() ==
      "Spotify playlist playback"
    let second = rejectCapabilityRequest(home, id1,
      CapabilityRequestSeams(now: proc(): string {.closure.} =
        "2026-12-22T11:00:00Z"))
    assert second.ok
    assert second.changed == false
    assert second.error == ""
    assert second.doc["updated_at"].getStr() == "2026-12-22T10:30:00Z"
    assert rawFile(home, id1) == rejectedRaw
    assert jsonFiles(home).len == 1
    removeDir(home)

  test "checked can become rejected and keeps its stored fields":
    let home = freshHome("waku-cap-req-reject-checked")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let tool = withSeams(home, "", gen)
    discard tool.fn(draftArgs())
    var doc = parseFile(home, id1)
    doc["state"] = %"checked"
    doc["dedupe"] = %*{"verdict": "new"}
    writeDocFile(home, id1, doc)
    let result = rejectCapabilityRequest(home, id1)
    assert result.ok
    assert result.changed
    assert result.doc["state"].getStr() == "rejected"
    assert result.doc["dedupe"]["verdict"].getStr() == "new"
    assert parseFile(home, id1)["state"].getStr() == "rejected"
    removeDir(home)

  test "published and publish_unknown refuse rejection without writes":
    for state in ["published", "publish_unknown"]:
      let home = freshHome("waku-cap-req-reject-" & state)
      let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
      let tool = withSeams(home, "", gen)
      discard tool.fn(draftArgs())
      var doc = parseFile(home, id1)
      doc["state"] = %state
      if state == "published":
        doc["publication"] = %*{"url": "https://github.com/o/r/issues/7"}
      writeDocFile(home, id1, doc)
      let before = rawFile(home, id1)
      let result = rejectCapabilityRequest(home, id1)
      assert result.ok == false
      assert result.changed == false
      assert result.error == "Capability request '" & id1 & "' is in state '" &
        state & "' and cannot be rejected. Nothing was saved."
      assert rawFile(home, id1) == before
      assert jsonFiles(home).len == 1
      removeDir(home)

  test "reject validates ids before disk and reports missing ids":
    let home = freshHome("waku-cap-req-reject-id")
    let invalid = rejectCapabilityRequest(home, "../escape")
    assert invalid.ok == false
    assert invalid.changed == false
    assert invalid.error == "Invalid request_id '../escape': expected cr_ followed by 16 lowercase hex characters. Nothing was saved."
    let missing = rejectCapabilityRequest(home, "cr_0000000000000099")
    assert missing.ok == false
    assert missing.changed == false
    assert missing.error == "Capability request 'cr_0000000000000099' was not found. Nothing was saved."
    assert jsonFiles(home).len == 0
    removeDir(home)

  test "reject write failure leaves the draft unchanged":
    let home = freshHome("waku-cap-req-reject-fail")
    let gen: CapabilityRequestIdGen = proc(): string {.closure.} = id1
    let tool = withSeams(home, "", gen)
    discard tool.fn(draftArgs())
    let before = rawFile(home, id1)
    let write: CapabilityRequestWrite =
      proc(path, data: string) {.closure.} =
        raise newException(OSError, "read-only")
    let result = rejectCapabilityRequest(home, id1,
      CapabilityRequestSeams(write: write))
    let path = home / "capability-requests" / (id1 & ".json")
    assert result.ok == false
    assert result.changed == false
    assert result.error == "Could not save capability request at " & path &
      ": read-only. Nothing was saved and nothing was sent."
    assert rawFile(home, id1) == before
    removeDir(home)
