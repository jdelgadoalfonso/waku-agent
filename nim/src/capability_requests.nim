## Capability requests, Phase 1: one atomic local draft store and the
## model-facing `capability_request` tool.
##
## The model can draft or revise a local request; `check` answers honestly
## that Phase 1 duplicate search is not built yet. Nothing here opens a
## socket, spawns a process or reads credentials, and no publication action
## exists in this module or its tool schema. Every file write goes through
## `atomicWriteFile` (or an injected test seam), and every store failure is
## reported as text at the tool boundary.

import std/algorithm
import std/json
import std/os
import std/strutils
import std/syncio
import std/sysrand
import std/times

import ./atomicwrite
import ./github
import ./mcp
import ./tools
import ./wire

const
  capabilityRequestSchemaVersion* = 1
  capabilityRequestMaxTitleBytes* = 120
  capabilityRequestBodyMaxBytes* = 8000
  capabilityRequestMaxListItems* = 8
  capabilityRequestDefaultRepo* = "ShenSeanChen/waku-agent"
  capabilityRequestDirName = "capability-requests"

type
  CapabilityRequestIdGen* = proc(): string {.closure.}
  CapabilityRequestClock* = proc(): string {.closure.}
  CapabilityRequestWrite* = proc(path, data: string) {.closure.}
  CapabilityRequestSeams* = object
    ## Nil fields use the production implementation. Tests inject the
    ## random id generator, the clock and the atomic-write boundary.
    newId*: CapabilityRequestIdGen
    now*: CapabilityRequestClock
    write*: CapabilityRequestWrite

proc nowUtcIso(): string =
  ## Same UTC ISO convention as `integrations.nim` (`...Z`, seconds).
  now().utc.format("yyyy-MM-dd'T'HH:mm:ss") & "Z"

proc randomRequestId*(): string =
  ## `cr_` plus 16 lowercase hex characters from the OS CSPRNG.
  result = "cr_"
  for b in urandom(8):
    result.add(int(b).toHex(2).toLowerAscii())

proc isValidRequestId*(requestId: string): bool =
  ## One safe file component: `cr_` followed by exactly 16 lowercase hex
  ## characters. Checked before any path is built or touched.
  if requestId.len != 19 or not requestId.startsWith("cr_"):
    return false
  for c in requestId[3 .. ^1]:
    if c notin {'0' .. '9', 'a' .. 'f'}:
      return false
  true

proc capabilityRequestDir*(home: string): string =
  ## `<home>/capability-requests`.
  home / capabilityRequestDirName

proc capabilityRequestPath*(home, requestId: string): string =
  ## Validated artifact path. Raises ValueError for an invalid id so no
  ## caller can turn a request id into path traversal.
  if not isValidRequestId(requestId):
    raise newException(ValueError, "invalid request_id")
  capabilityRequestDir(home) / (requestId & ".json")

proc normalizeFingerprintField*(value: string): string =
  ## Trim surrounding whitespace, collapse internal whitespace and fold
  ## ASCII case. Non-ASCII text is preserved.
  var words: seq[string] = @[]
  for word in value.splitWhitespace():
    words.add(word)
  words.join(" ").toLowerAscii()

proc fingerprintMaterial*(targetRepo, goal, missingCapability: string): string =
  ## Length-prefixed fields make the separators unambiguous even when a
  ## field contains `|`, newlines or the other fields' text.
  proc field(value: string): string =
    let normalized = normalizeFingerprintField(value)
    $normalized.len & ":" & normalized
  field(targetRepo) & "|" & field(goal) & "|" & field(missingCapability)

proc fingerprintFor*(targetRepo, goal, missingCapability: string): string =
  ## SHA-256 over the normalized target repo, goal and missing capability.
  sha256Hex(fingerprintMaterial(targetRepo, goal, missingCapability))

proc invalidIdError(requestId: string): string =
  "Invalid request_id '" & requestId &
    "': expected cr_ followed by 16 lowercase hex characters. Nothing was saved."

proc notFoundError(requestId: string): string =
  "Capability request '" & requestId & "' was not found. Nothing was saved."

proc writeFailure(path, detail: string): string =
  "Could not save capability request at " & path & ": " & detail &
    ". Nothing was saved and nothing was sent."

proc resolveTargetRepo(explicit, configured: string): string =
  let explicit = explicit.strip()
  if explicit.len > 0:
    return explicit
  let configured = configured.strip()
  if configured.len > 0:
    return configured
  capabilityRequestDefaultRepo

proc orNotProvided(value: string): string =
  if value.strip().len > 0: value.strip() else: "Not provided"

proc listOrNotProvided(items: seq[string]): string =
  if items.len == 0:
    return "Not provided"
  var lines: seq[string] = @[]
  for item in items:
    lines.add("- " & item)
  lines.join("\n")

proc buildIssueBody*(requestId, goal, missingCapability, expectedOutcome: string,
    attemptedTools, acceptanceCriteria: seq[string],
    footprintRung: string): string =
  ## Deterministic public Markdown following `.github/ISSUE_TEMPLATE/
  ## feature_request.md`; unanswered questions render `Not provided` and
  ## the stable request id rides a hidden HTML comment.
  result =
    "<!-- waku-capability-request: " & requestId & " -->\n\n" &
    "**What you're trying to do** — the goal, not the implementation. " &
    "What are you trying to get waku to do for you?\n\n" &
    orNotProvided(goal) & "\n\n" &
    "**Missing capability** — the absent behavior, not a prescribed " &
    "implementation.\n\n" &
    orNotProvided(missingCapability) & "\n\n" &
    "**Expected outcome** — an observable result that would satisfy " &
    "the request.\n\n" &
    orNotProvided(expectedOutcome) & "\n\n" &
    "**Attempted tools** — up to eight tools and their relevant outcomes.\n\n" &
    listOrNotProvided(attemptedTools) & "\n\n" &
    "**Acceptance criteria** — up to eight testable requirements.\n\n" &
    listOrNotProvided(acceptanceCriteria) & "\n\n" &
    "**Where it belongs on the [footprint ladder](../../CONTRIBUTING.md)** — " &
    "the model's suggested rung, not a maintainer decision.\n\n" &
    orNotProvided(footprintRung) & "\n\n" &
    "**Who else needs this?**\n\nNot provided\n\n" &
    "**Would you want to build it?**\n\nNot provided\n"

proc buildDoc(requestId, fingerprint, state, title, goal, missingCapability,
    expectedOutcome: string, attemptedTools, acceptanceCriteria: seq[string],
    footprintRung, targetRepo, issueBody, createdAt, updatedAt: string): JsonNode =
  result = newJObject()
  result["schema_version"] = %capabilityRequestSchemaVersion
  result["request_id"] = %requestId
  result["fingerprint"] = %fingerprint
  result["state"] = %state
  result["title"] = %title
  result["goal"] = %goal
  result["missing_capability"] = %missingCapability
  result["expected_outcome"] = %expectedOutcome
  result["attempted_tools"] = %attemptedTools
  result["acceptance_criteria"] = %acceptanceCriteria
  result["footprint_rung"] = %footprintRung
  result["target_repo"] = %targetRepo
  result["issue_body"] = %issueBody
  result["created_at"] = %createdAt
  result["updated_at"] = %updatedAt
  result["dedupe"] = newJNull()
  result["publication"] = newJNull()

proc parseStringList(args: JsonNode, key: string):
    tuple[ok: bool, items: seq[string], error: string] =
  let node = if args.isNil: newJNull() else: args.jget(key)
  if node.kind == JNull:
    return (true, @[], "")
  if node.kind != JArray or node.len > capabilityRequestMaxListItems:
    return (false, @[],
      "Invalid " & key & ": expected an array of at most 8 strings. Nothing was saved.")
  var items: seq[string] = @[]
  for item in node:
    if item.kind != JString:
      return (false, @[],
        "Invalid " & key & ": expected an array of at most 8 strings. Nothing was saved.")
    items.add(item.getStr())
  return (true, items, "")

type
  ScanEntry = tuple[path: string, doc: JsonNode]

proc scanError(path, detail: string): string =
  "Could not scan capability requests at " & path & ": " & detail &
    ". Nothing was saved."

proc scanDocs(home: string):
    tuple[ok: bool, entries: seq[ScanEntry], error: string] =
  ## Every valid JSON artifact under the store, sorted by path. A missing
  ## store directory is an empty result; walk, read, parse, shape and
  ## request_id mismatches return an honest error naming the path instead
  ## of exposing a partial store. Invalid-id filenames are ignored.
  let dir = capabilityRequestDir(home)
  if not dirExists(dir):
    return (true, @[], "")
  var files: seq[string] = @[]
  try:
    for path in walkFiles(dir / "*.json"):
      files.add(path)
  except IOError, OSError:
    return (false, @[], scanError(dir, getCurrentExceptionMsg()))
  files.sort()
  var entries: seq[ScanEntry] = @[]
  for path in files:
    let name = extractFilename(path)
    if not name.endsWith(".json"):
      continue
    let requestId = name[0 ..< name.len - 5]
    if not isValidRequestId(requestId):
      continue
    var raw = ""
    try:
      raw = readFile(path)
    except IOError, OSError:
      return (false, @[], scanError(path, getCurrentExceptionMsg()))
    var doc: JsonNode
    try:
      doc = parseJson(raw)
    except JsonParsingError:
      return (false, @[], scanError(path, "invalid JSON"))
    if doc.kind != JObject:
      return (false, @[], scanError(path, "document is not a JSON object"))
    let storedId = doc.jget("request_id").getStr()
    if storedId != requestId:
      return (false, @[], scanError(path,
        "stored request_id '" & storedId & "' does not match filename '" &
        requestId & "'"))
    entries.add((path: path, doc: doc))
  return (true, entries, "")

proc loadCapabilityRequest*(home, requestId: string):
    tuple[ok: bool, doc: JsonNode, path: string, error: string] =
  ## Read one stored artifact after validating the id before any disk
  ## access. T3's CLI inspection and rejection reuse this boundary.
  if not isValidRequestId(requestId):
    return (false, newJNull(), "", invalidIdError(requestId))
  let path = capabilityRequestDir(home) / (requestId & ".json")
  if not fileExists(path):
    return (false, newJNull(), path, notFoundError(requestId))
  try:
    let doc = parseJson(readFile(path))
    if doc.kind != JObject:
      return (false, newJNull(), path,
        "Capability request '" & requestId &
        "' is not a JSON object. Nothing was saved.")
    if doc.jget("request_id").getStr() != requestId:
      return (false, newJNull(), path,
        "Capability request '" & requestId &
        "' has a mismatched request_id. Nothing was saved.")
    return (true, doc, path, "")
  except JsonParsingError:
    return (false, newJNull(), path,
      "Could not read capability request '" & requestId & "': " &
      getCurrentExceptionMsg() & ". Nothing was saved.")
  except IOError, OSError:
    return (false, newJNull(), path,
      "Could not read capability request '" & requestId & "': " &
      getCurrentExceptionMsg() & ". Nothing was saved.")

proc listCapabilityRequests*(home: string):
    tuple[ok: bool, docs: seq[JsonNode], error: string] =
  ## Every stored document, sorted by path, or the same honest scan error.
  let scanned = scanDocs(home)
  if not scanned.ok:
    return (false, @[], scanned.error)
  var docs: seq[JsonNode] = @[]
  for entry in scanned.entries:
    docs.add(entry.doc)
  (true, docs, "")

proc writeDoc(path, data: string, seams: CapabilityRequestSeams) =
  if not seams.write.isNil:
    seams.write(path, data)
  else:
    atomicWriteFile(path, data)

proc nowStamp(seams: CapabilityRequestSeams): string =
  if not seams.now.isNil: seams.now() else: nowUtcIso()

proc newId(seams: CapabilityRequestSeams): string =
  if not seams.newId.isNil: seams.newId() else: randomRequestId()

proc publishedUrl(doc: JsonNode): string =
  ## Read the recorded URL without assuming one future publication shape.
  let publication = doc.jget("publication")
  if publication.kind == JString:
    return publication.getStr()
  if publication.kind == JObject:
    for key in ["url", "issue_url"]:
      let url = publication.jget(key).getStr()
      if url.len > 0:
        return url
  ""

proc existingResponse(doc: JsonNode, path: string): string =
  let requestId = doc.jget("request_id").getStr()
  let state = doc.jget("state").getStr("draft")
  let target = doc.jget("target_repo").getStr()
  if state == "published":
    let url = publishedUrl(doc)
    if url.len > 0:
      return "Capability request " & requestId & " at " & path &
        " is published: " & url & ". Nothing was sent."
    return "Existing capability request " & requestId & " at " & path &
      " (state " & state & ", target " & target & "). Nothing was sent."
  "Existing capability request " & requestId & " at " & path &
    " (state " & state & ", target " & target & "). Nothing was sent."

proc draftRequest(home, configuredRepo: string, args: JsonNode,
    seams: CapabilityRequestSeams): string =
  let title = strArg(args, "title")
  if title.len < 1 or title.len > capabilityRequestMaxTitleBytes or
      title.find('\n') >= 0 or title.find('\r') >= 0:
    return "Invalid title: must be 1-120 UTF-8 bytes and contain no newline. Nothing was saved."
  let goal = strArg(args, "goal")
  if goal.strip().len == 0:
    return "Invalid goal: must not be empty. Nothing was saved."
  let missingCapability = strArg(args, "missing_capability")
  if missingCapability.strip().len == 0:
    return "Invalid missing_capability: must not be empty. Nothing was saved."
  let expectedOutcome = strArg(args, "expected_outcome")
  let footprintRung = strArg(args, "footprint_rung")
  let targetRepo = resolveTargetRepo(strArg(args, "target_repo"), configuredRepo)
  if not validRepo(targetRepo):
    return "'" & targetRepo &
      "' is not a valid repo — use the owner/name form, e.g. octocat/Hello-World. Nothing was saved."
  let attempted = parseStringList(args, "attempted_tools")
  if not attempted.ok:
    return attempted.error
  let acceptance = parseStringList(args, "acceptance_criteria")
  if not acceptance.ok:
    return acceptance.error

  # The marker length is fixed, so a placeholder id checks the exact body
  # size before an id is generated or disk is touched.
  let bodyCheck = buildIssueBody("cr_" & "0".repeat(16), goal,
    missingCapability, expectedOutcome, attempted.items, acceptance.items,
    footprintRung)
  if bodyCheck.len > capabilityRequestBodyMaxBytes:
    return "Invalid capability request: generated issue_body is " &
      $bodyCheck.len & " bytes, over the 8000-byte limit. Nothing was saved."

  let fingerprint = fingerprintFor(targetRepo, goal, missingCapability)
  let requestIdArg = strArg(args, "request_id")

  if requestIdArg.len == 0:
    let scanned = scanDocs(home)
    if not scanned.ok:
      return scanned.error
    for entry in scanned.entries:
      if entry.doc.jget("fingerprint").getStr() == fingerprint:
        return existingResponse(entry.doc, entry.path)
    let requestId = newId(seams)
    if not isValidRequestId(requestId):
      return "Could not generate a valid capability request id. Nothing was saved."
    let path = capabilityRequestDir(home) / (requestId & ".json")
    if fileExists(path):
      return "Capability request id '" & requestId &
        "' already exists. Nothing was saved."
    let stamp = nowStamp(seams)
    let issueBody = buildIssueBody(requestId, goal, missingCapability,
      expectedOutcome, attempted.items, acceptance.items, footprintRung)
    let doc = buildDoc(requestId, fingerprint, "draft", title, goal,
      missingCapability, expectedOutcome, attempted.items, acceptance.items,
      footprintRung, targetRepo, issueBody, stamp, stamp)
    try:
      writeDoc(path, pretty(doc, 2) & "\n", seams)
    except IOError, OSError:
      return writeFailure(path, getCurrentExceptionMsg())
    return "Drafted capability request " & requestId & " at " & path &
      " (target " & targetRepo & "). Nothing was sent."

  if not isValidRequestId(requestIdArg):
    return invalidIdError(requestIdArg)
  let loaded = loadCapabilityRequest(home, requestIdArg)
  if not loaded.ok:
    return loaded.error
  let existing = loaded.doc
  let state = existing.jget("state").getStr("draft")
  if state notin ["draft", "checked"]:
    return "Capability request '" & requestIdArg & "' is in state '" &
      state & "' and cannot be revised. Nothing was saved."
  let scanned = scanDocs(home)
  if not scanned.ok:
    return scanned.error
  for entry in scanned.entries:
    if entry.doc.jget("request_id").getStr() == requestIdArg:
      continue
    if entry.doc.jget("fingerprint").getStr() == fingerprint:
      return "Capability request fingerprint matches existing request '" &
        entry.doc.jget("request_id").getStr() &
        "'; refusing to overwrite it. Nothing was saved."
  let stamp = nowStamp(seams)
  let createdAt = existing.jget("created_at").getStr()
  let issueBody = buildIssueBody(requestIdArg, goal, missingCapability,
    expectedOutcome, attempted.items, acceptance.items, footprintRung)
  let doc = buildDoc(requestIdArg, fingerprint, "draft", title, goal,
    missingCapability, expectedOutcome, attempted.items, acceptance.items,
    footprintRung, targetRepo, issueBody, createdAt, stamp)
  try:
    writeDoc(loaded.path, pretty(doc, 2) & "\n", seams)
  except IOError, OSError:
    return writeFailure(loaded.path, getCurrentExceptionMsg())
  return "Revised capability request " & requestIdArg & " at " &
    loaded.path & " (target " & targetRepo & ", state draft). Nothing was sent."

proc rejectCapabilityRequest*(home, requestId: string,
    seams: CapabilityRequestSeams = CapabilityRequestSeams()):
    tuple[ok, changed: bool, doc: JsonNode, error: string] =
  ## Store-level rejection for T3: `draft`/`checked` become `rejected`,
  ## a repeated reject is idempotent with no timestamp change, and
  ## `published`/`publish_unknown` refuse without mutation. No deletion.
  let loaded = loadCapabilityRequest(home, requestId)
  if not loaded.ok:
    return (false, false, newJNull(), loaded.error)
  let doc = loaded.doc
  let state = doc.jget("state").getStr("draft")
  if state == "rejected":
    return (true, false, doc, "")
  if state notin ["draft", "checked"]:
    return (false, false, newJNull(),
      "Capability request '" & requestId & "' is in state '" & state &
      "' and cannot be rejected. Nothing was saved.")
  doc["state"] = %"rejected"
  doc["updated_at"] = %nowStamp(seams)
  try:
    writeDoc(loaded.path, pretty(doc, 2) & "\n", seams)
  except IOError, OSError:
    return (false, false, newJNull(),
      writeFailure(loaded.path, getCurrentExceptionMsg()))
  return (true, true, doc, "")

const
  capabilityRequestCliUsage =
    "Usage: waku capability-request list|show <request-id>|reject <request-id>"

proc capabilityRequestListCmd(home: string): int =
  let listed = listCapabilityRequests(home)
  if not listed.ok:
    stderr.writeLine(listed.error)
    return 1
  if listed.docs.len == 0:
    stdout.writeLine("No capability requests.")
    return 0
  for doc in listed.docs:
    var line = doc.jget("request_id").getStr() & "  " &
      doc.jget("state").getStr("draft") & "  " &
      doc.jget("title").getStr() & "  " &
      doc.jget("target_repo").getStr()
    let url = publishedUrl(doc)
    if url.len > 0:
      line.add("  " & url)
    stdout.writeLine(line)
  return 0

proc capabilityRequestShowCmd(home: string, args: seq[string]): int =
  if args.len != 2:
    stderr.writeLine("Usage: waku capability-request show <request-id>")
    return 1
  let requestId = args[1]
  let loaded = loadCapabilityRequest(home, requestId)
  if not loaded.ok:
    stderr.writeLine(loaded.error)
    return 1
  let doc = loaded.doc
  stdout.writeLine("Request: " & doc.jget("request_id").getStr(requestId))
  stdout.writeLine("State: " & doc.jget("state").getStr("draft"))
  stdout.writeLine("Target: " & doc.jget("target_repo").getStr())
  stdout.writeLine("Title: " & doc.jget("title").getStr())
  stdout.writeLine("")
  stdout.write(doc.jget("issue_body").getStr())
  return 0

proc capabilityRequestRejectCmd(home: string, args: seq[string]): int =
  if args.len != 2:
    stderr.writeLine("Usage: waku capability-request reject <request-id>")
    return 1
  let requestId = args[1]
  let outcome = rejectCapabilityRequest(home, requestId)
  if not outcome.ok:
    stderr.writeLine(outcome.error)
    return 1
  if not outcome.changed:
    stdout.writeLine("Capability request '" & requestId &
      "' is already rejected.")
    return 0
  stdout.writeLine("Rejected " & requestId & ".")
  return 0

proc runCapabilityRequestCmd*(home: string, args: seq[string]): int =
  ## Human CLI for Phase 1 local requests: list, show and reject only.
  ## It reads and rejects local JSON artifacts; no network, no model and
  ## no publication action exist here.
  if args.len == 0:
    stderr.writeLine(capabilityRequestCliUsage)
    return 1
  case args[0]
  of "list":
    if args.len != 1:
      stderr.writeLine(capabilityRequestCliUsage)
      return 1
    capabilityRequestListCmd(home)
  of "show":
    capabilityRequestShowCmd(home, args)
  of "reject":
    capabilityRequestRejectCmd(home, args)
  else:
    stderr.writeLine(capabilityRequestCliUsage)
    return 1

proc wrongTypeIdentityArg(args: JsonNode, key: string): bool =
  if args.isNil or args.kind != JObject or not args.hasKey(key):
    return false
  let node = args[key]
  node.kind != JString and node.kind != JNull

proc handleCapabilityRequest(home, configuredRepo: string, args: JsonNode,
    seams: CapabilityRequestSeams): string =
  if wrongTypeIdentityArg(args, "request_id"):
    return "Invalid request_id: expected a string. Nothing was saved."
  if wrongTypeIdentityArg(args, "target_repo"):
    return "Invalid target_repo: expected a string. Nothing was saved."
  let action = strArg(args, "action").strip()
  case action
  of "draft":
    draftRequest(home, configuredRepo, args, seams)
  of "check":
    "Capability request check is unavailable in Phase 1: duplicate search is not implemented yet. Nothing was sent."
  else:
    "Unknown capability_request action '" & action &
      "'. Allowed actions: draft, check. Nothing was saved and nothing was sent."

proc makeCapabilityRequestTool*(home: string, configuredRepo: string = "",
    seams: CapabilityRequestSeams = CapabilityRequestSeams()): Tool =
  ## Always-registered local draft tool, tagged `capability` so the
  ## per-turn filter can omit it from unrelated turns. It has no
  ## credentials, no network and no publication action.
  let capturedHome = home
  let capturedRepo = configuredRepo
  let capturedSeams = seams
  Tool(name: "capability_request",
    description: "Draft a local capability request when the user asks for " &
      "a missing feature or a goal is blocked by an absent tool. action " &
      "draft writes one local JSON document under .waku/capability-requests " &
      "and sends nothing; action check is unavailable in Phase 1. This tool " &
      "has no credentials, no network, and no issue-creation action.",
    inputSchema: %*{"type": "object",
      "properties": {
        "action": {"type": "string", "enum": ["draft", "check"],
          "description": "draft creates or revises a local request; check is unavailable in Phase 1"},
        "request_id": {"type": "string",
          "description": "existing cr_... id to revise; leave empty for a new draft"},
        "title": {"type": "string",
          "description": "public issue title, 1-120 UTF-8 bytes, no newline"},
        "goal": {"type": "string",
          "description": "public: what the person wants Waku to accomplish"},
        "missing_capability": {"type": "string",
          "description": "public: the absent behavior, not a prescribed implementation"},
        "expected_outcome": {"type": "string",
          "description": "public: observable result that would satisfy the request"},
        "attempted_tools": {"type": "array", "items": {"type": "string"},
          "maxItems": 8,
          "description": "public: up to eight attempted tools and their outcomes"},
        "acceptance_criteria": {"type": "array", "items": {"type": "string"},
          "maxItems": 8,
          "description": "public: up to eight testable requirements"},
        "footprint_rung": {"type": "string",
          "description": "public: suggested footprint ladder rung"},
        "target_repo": {"type": "string",
          "description": "owner/name; defaults to settings repo, then ShenSeanChen/waku-agent"}},
      "required": ["action"]},
    fn: proc(args: JsonNode): string =
      handleCapabilityRequest(capturedHome, capturedRepo, args, capturedSeams),
    tags: @["capability"])
