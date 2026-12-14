## Research starts from what the brain already knows (spec 009 A).
##
## Port of `waku/memory/brain.py`: a research turn used to start from
## nothing, repeating whole searches instead of starting from the first
## report. When a turn is research (the `research-report` skill matched)
## and a memory backend is connected, this module runs the searches BEFORE
## the model's first call, reads each earlier report it found ONCE through
## the backend's `get` (at most `reportReadLimit`) and keeps only its
## digest, hands back what they found as the turn's Used list (plus one
## tool event per search, the shape the loop emits for a model's own
## calls, marked `read_first`), and writes the "What the company brain
## already knows" block for the system prompt — reports first, then the
## rest, newest first, each report as its indented digest. A search or a
## get that fails is skipped: a turn never waits on one or fails for it,
## and a report without a digest keeps its search snippet.
##
## BACKEND. Python reads Waku Memory (hosted) through an injected search
## callable and never sees the transport; this port does the same, and
## the first backend is Engram over MCP (`engram_mem_search` in the
## agent's own registry — no new connection, the tools are already
## connected). `brainBackendFor` finds it there; nothing found means the
## whole read path is off, exactly like Python with no Waku Memory.
##
## SCOPES. Python asks memory for `scope: "all"` and files a report under
## `project:Company brain`. Engram has no projects to invent: its scopes
## are project/personal/global, so the same two-way split maps as
## `global` (knowledge about the world, readable by every agent —
## waku.one's Knowledge) for company research and `personal` (about the
## person) for everything else, and a search without a scope filter is
## "everywhere" (Python's "all"). Engram's `type` replaces Waku
## Memory's `kind`: a report is filed as `discovery`.
##
## Two deliberate divergences, both from the transport shape: Engram
## answers text (`Found N memories:…`), not Waku Memory's JSON entries,
## so `brainEntries` parses the text rows (`[n] #id (type) — title` plus
## the lines under it, capped like Python's `TEXT_CHARS`) instead of
## JSON, and a report's text carries no date, so the Used list's
## `created_at` is empty rather than invented.

import std/json
import std/re
import std/strutils

import ./tools
import ./wire

const
  reportMarkerOf* = "<!-- waku-report v1 -->"
    ## The line that opens a research report (spec 007's marker). Declared
    ## here because a memory that IS a report is recognized by it; the
    ## writer lives in `reports.nim`.

  researchSkill* = "research-report"
    ## The skill whose trigger marks a turn as research. Its matcher is
    ## the detector: no second heuristic to drift from what the skill
    ## itself answers to.
  brainHeading* = "What the company brain already knows"
  brainSearchTool* = "engram_mem_search"
    ## The tool name the model would call for the same search, and the
    ## name the read path notifies its searches under.
  brainGetTool* = "engram_mem_get_observation"
    ## The tool that reads one memory whole by id (`mem_get_observation`
    ## on the Engram server, verified live). The read-first digest path
    ## calls it once per earlier report it found.
  companyScope* = "global"
    ## Where company/market research lives (Python's `COMPANY_PROJECT`,
## which is a project; Engram's scopes are project/personal/global, so
## shared knowledge is `global`): readable by every agent on the machine.
  personalScope* = "personal"
    ## What is about the person rather than the work (Python's `global`,
## which in Engram's vocabulary is the company brain instead).
  reportType* = "discovery"
    ## Engram's `type` for a research report (Python's `kind: semantic`).
  subjectLimit* = 6
  companyLimit* = 3
  reportReadLimit* = 3
    ## At most this many earlier reports are read whole for their digest
    ## (Python's `REPORT_LIMIT`, which also caps the second search — here
    ## that cap is `companyLimit`).
  textChars* = 600

  fillerWords = ["a", "an", "the", "of", "for", "on", "about",
    "and", "or", "to", "in", "into", "with", "vs", "versus",
    "me", "my", "our", "us", "we", "i", "you", "please",
    "can", "could", "would", "will", "do", "does", "did",
    "tell", "show", "give", "find", "look", "up", "research",
    "researching", "compare", "comparing", "who", "what", "which",
    "whats", "how", "is", "are", "was", "were", "be", "latest",
    "new", "current", "report", "write", "make", "get", "some",
    "any", "all"]

type
  BrainBackend* = object
    ## A connected memory to read first: `search` runs one query and
    ## answers text, `get` reads one memory whole by id. The zero value
    ## (nil `search`) is disconnected — the read path is off, like
    ## Python's `search=None`. A nil `get` (or nil `digest`) leaves the
    ## digest path off: reports keep their search snippet, like Python
    ## with `get=None`.
    ##
    ## `digest` is injected (it lives in `reports.nim`, which imports
    ## this module, so naming it here would circle the imports): the
    ## wiring passes the real one, tests pass a stub or none.
    search*: proc(args: JsonNode): string {.closure.}
    get*: proc(args: JsonNode): string {.closure.}
    digest*: proc(body: string): string {.closure.}

proc brainConnected*(b: BrainBackend): bool =
  ## There is a memory to read first.
  not b.search.isNil

proc brainBackendFor*(tools: ToolRegistry): BrainBackend =
  ## The read-first backend in an already-built registry: the memory
  ## search tool and the get-one tool, each by its model name. Nothing
  ## found, nothing connected — each side independently.
  for t in tools.tools:
    if t.name == brainSearchTool:
      result.search = t.fn
    elif t.name == brainGetTool:
      result.get = t.fn

proc isResearch*(skillNames: seq[string]): bool =
  ## The trigger skill fired.
  researchSkill in skillNames

proc subject*(message: string): string =
  ## The message without the words that only ask for research:
  ## "research the competitors of mem0" -> "competitors mem0".
  ## Port of `brain.subject` (same filler list, same fallback).
  var kept: seq[string] = @[]
  for w in message.toLower().splitWhitespace():
    let word = w.strip(chars = {'.', ',', '?', '!', ':', ';', '(', ')',
      '"', '\''})
    if word.len > 0 and word notin fillerWords:
      kept.add(word)
  if kept.len > 0: kept.join(" ") else: message.strip()

proc startsMarker*(body: string): bool =
  ## A report opens with the marker, whatever indent precedes it.
  var s2 = body
  while s2.len > 0 and s2[0] in {' ', '\t'}:
    s2 = s2[1 .. ^1]
  s2.startsWith(reportMarkerOf)

proc reportTitle*(body: string): string =
  ## A report's `# ` line, when the body that came back still has it.
  ## Port of Python's `_title`.
  for line in body.splitLines():
    if line.startsWith("# "):
      return line[2 .. ^1].strip()
  ""

proc firstSummaryLine*(body: string): string =
  ## The first bullet under a report's `## Summary`, when the body that
  ## came back still has that section. Port of Python's
  ## `_first_summary_line`.
  var inside = false
  for line in body.splitLines():
    if line.startsWith("## "):
      inside = line[3 .. ^1].strip().toLowerAscii() == "summary"
    elif inside:
      let item = line.strip()
      if item.startsWith("- ") or item.startsWith("* "):
        return item[2 .. ^1].strip()
  ""

let
  fenceRe = re(r"```.*?```", {reDotAll})
    ## A fenced code block, possibly spanning lines.
  loneFenceRe = re(r"```\w*")
    ## A fence run left open (or the tag of one already removed).
  commentRe = re(r"<!--.*?-->", {reDotAll})
    ## An HTML comment — the report marker among them.
  jsonPairRe = re("""\\?"?[\w$.\- ]*\\?"\s*:\s*(?:\\?"(?:[^"\\]|\\.)*?\\?"|-?[\d.]+|true|false|null)""")
    ## One JSON `"key": value` pair, plain or backslash-escaped.
  jsonDebrisRe = re("""\\?"\s*[}\]]+|[{}\[\]]+|\\\"|(?<=\s),(?=\s)|^\s*[,:]+""")
    ## Brackets, stray quotes and commas left after the pairs are gone.
  punctSpaceRe = re(r"\s+([,;.])")
  multiCommaRe = re(r"[,;](?:\s*[,;])+")

proc proseOf*(text: string): string =
  ## `text` without fenced code, comments (the report marker among them)
  ## and JSON fragments, on one line. Port of Python's `_prose`: Waku
  ## Memory's `<<match>>` marks stay where they are in prose.
  var cleaned = text.replace(commentRe, " ")
  cleaned = cleaned.replace(fenceRe, " ")
  cleaned = cleaned.replace(loneFenceRe, " ")
  cleaned = cleaned.replace(jsonPairRe, " ")
  cleaned = cleaned.replace(jsonDebrisRe, " ")
  cleaned = cleaned.splitWhitespace().join(" ")
  cleaned = cleaned.replace(punctSpaceRe, "$1")
  cleaned = cleaned.replace(multiCommaRe, ",")
  cleaned.strip(chars = {' ', ',', ';', ':'})

proc clipText*(text: string): string =
  ## `text` capped at `textChars`, ellipsis included. Port of Python's
  ## `_clip`.
  if text.len > textChars:
    text[0 ..< textChars - 1] & "…"
  else:
    text

proc entryText*(body: string, isReport: bool): string =
  ## What one memory may put in the prompt: a report's first Summary line
  ## (its title is shown beside it), any other memory's prose — capped at
  ## `textChars`. Port of Python's `_text`.
  if isReport:
    clipText(firstSummaryLine(body))
  else:
    clipText(proseOf(body))

proc jsonEntries*(doc: JsonNode): seq[JsonNode] =
  ## Waku Memory's own answer shape (`{"entries": [...]}`), read exactly
  ## like Python's `_entries`/`_is_report`/`_title`/`_text`: an entry
  ## without an id is skipped, a report is one whose body opens with the
  ## marker or whose kind is `semantic`, and its title is its `# ` line.
  if doc.kind != JObject:
    return
  let entries = doc.jget("entries")
  if entries.kind != JArray:
    return
  for e in entries:
    if e.kind != JObject:
      continue
    let id = e.jget("id").getStr()
    if id.len == 0:
      continue
    let body = e.jget("body").getStr()
    let snippet = e.jget("snippet").getStr()
    let whole = if body.len > 0: body else: snippet
    let kind = e.jget("kind").getStr()
    let isRep = startsMarker(whole) or kind == "semantic"
    result.add(%*{"id": id,
      "title": (if isRep: reportTitle(whole) else: ""),
      "text": entryText(whole, isRep),
      "created_at": e.jget("created_at").getStr(),
      "kind": kind, "report": isRep})

proc brainEntries*(text: string): seq[JsonNode] =
  ## One `{id, title, text, created_at, kind, report}` per hit. Three
  ## shapes are accepted, in this order: Waku Memory's JSON `entries`
  ## (Python's shape), a JSON envelope whose `result` holds Engram's text
  ## rows, and those rows themselves (`[n] #id (type) — title` plus the
  ## lines under them — a JSON string keeps its newlines ESCAPED, so the rows
  ## are only lines once the envelope is unwrapped). Rows without an id
  ## are skipped, like Python's entries without one, and each text is
  ## capped at `textChars`, ellipsis included.
  result = @[]
  try:
    let doc = parseJson(text)
    if doc.kind == JObject and doc.hasKey("entries"):
      return jsonEntries(doc)
    if doc.kind == JObject and doc.jget("result").kind == JString:
      return brainEntries(doc.jget("result").getStr())
  except JsonParsingError:
    discard
  var curId = ""
  var curTitle = ""
  var curLines: seq[string] = @[]
  var curKind = ""
  template flushEntry() =
    if curId.len > 0:
      let body = curLines.join("\n")
      let isRep = startsMarker(body) or curKind == reportType
      result.add(%*{"id": curId, "title": curTitle,
        "text": entryText(body, isRep), "created_at": %"", "kind": curKind,
        "report": isRep})
      curId = ""
      curTitle = ""
      curKind = ""
      curLines = @[]
  for line in text.splitLines():
    let s = line.strip()
    if s.len > 3 and s[0] == '[':
      let close = s.find(']')
      # A bracket-less `[` line is no header, and `find` from a -1 start
      # raises before the guard below can skip it — so each search only
      # runs from a found predecessor.
      let hash = if close >= 0: s.find('#', close) else: -1
      let dash = if hash >= 0: s.find("—", hash) else: -1
      if close > 0 and hash > close:
        flushEntry()
        let idEnd = s.find(' ', hash)
        curId = if idEnd > hash: s[hash ..< idEnd] else: s[hash .. ^1]
        if dash > 0:
          curTitle = s[dash + 3 .. ^1].strip()
          # "(discovery)" sits between the id and the dash
          let open = s.find('(', close)
          let closeParen = s.find(')', close)
          if open > close and closeParen > open:
            curKind = s[open + 1 ..< closeParen].strip()
        curLines = @[]
        continue
    if curId.len > 0 and s.len > 0:
      curLines.add(s)
  flushEntry()

proc digestReady*(b: BrainBackend): bool =
  ## The digest path is on: a `get` to read with and a `digest` to
  ## shrink with. Either nil leaves reports on their search snippet.
  not b.get.isNil and not b.digest.isNil

proc parseGetId*(id: string, n: var int): bool =
  ## An entry id as the get tool's integer: `"#12"` and `"12"` read
  ## `12`; anything else is not callable (the snippet stands in without
  ## spending a failed call).
  var s = id.strip()
  if s.startsWith("#"):
    s = s[1 .. ^1]
  if s.len == 0:
    return false
  for c in s:
    if c notin {'0' .. '9'}:
      return false
  try:
    n = parseInt(s)
    true
  except ValueError:
    false

proc reportBody*(text: string): string =
  ## The full report body in a get answer, or "" when it holds none.
  ## Two shapes: Waku Memory's (`{"memory": {...}}` with `body`, else
  ## the dict itself) and Engram's (`{"result": text}`, verified live).
  ## Only a body opening with the marker counts — anything else is a
  ## fact or a note, and the snippet already covers it.
  var answer: JsonNode
  try:
    answer = parseJson(text)
  except JsonParsingError:
    return ""
  if answer.kind != JObject:
    return ""
  var candidate = ""
  let mem = answer.jget("memory")
  if mem.kind == JObject:
    candidate = mem.jget("body").getStr()
    if candidate.len == 0:
      candidate = mem.jget("content").getStr()
  elif answer.jget("result").kind == JString:
    candidate = answer.jget("result").getStr()
  elif answer.jget("body").kind == JString:
    candidate = answer.jget("body").getStr()
  if candidate.strip(leading = true, trailing = false)
      .startsWith(reportMarkerOf):
    return candidate
  ""

proc readReport*(backend: BrainBackend, id: string): tuple[body, digest: string] =
  ## One earlier report's whole body and its digest, or ("", "") when
  ## the read failed or the memory is not a report. One `get` call at
  ## most: a failed read keeps the search snippet and the turn goes on.
  ## Port of Python's `_report_body` plus the digest read in `read_first`.
  if not digestReady(backend):
    return ("", "")
  var n = 0
  if not parseGetId(id, n):
    return ("", "")
  var text = ""
  try:
    text = backend.get(%*{"id": n})
  except CatchableError:
    return ("", "")
  except Defect:
    return ("", "")
  let body = reportBody(text)
  if body.len == 0:
    return ("", "")
  try:
    (body, backend.digest(body))
  except CatchableError:
    (body, "")
  except Defect:
    (body, "")

proc reportDigest*(backend: BrainBackend, id: string): string =
  ## One earlier report's digest, read with the backend's get, or ""
  ## when the read failed or the memory is not a report. Port of
  ## Python's `_report_digest` (which catches everything: the snippet
  ## stands in and the turn goes on).
  readReport(backend, id).digest

proc brainContext*(used: seq[JsonNode],
    digests: JsonNode = newJObject()): string =
  ## The block the model reads before it researches. Reports first,
  ## since a report is the thing to start from, then everything else,
  ## newest first. Port of Python's `context`: a report renders its
  ## digest (indented) when one was read, else its search snippet, and
  ## names the get tool the model can call for the whole report — here
  ## `brainGetTool`, the name it carries in this agent's registry.
  if used.len == 0:
    return ""
  var byDate = used
  for i in 1 ..< byDate.len:
    let key = byDate[i]
    var j = i - 1
    while j >= 0 and byDate[j].jget("created_at").getStr() <
        key.jget("created_at").getStr():
      byDate[j + 1] = byDate[j]
      dec j
    byDate[j + 1] = key
  var ordered: seq[JsonNode] = @[]
  for u in byDate:
    if u.jget("report").getBool():
      ordered.add(u)
  for u in byDate:
    if not u.jget("report").getBool():
      ordered.add(u)
  var lines = @["\n" & brainHeading & " (from Waku Memory, searched " &
    "before this turn; each item has the date it was saved):"]
  for u in ordered:
    let id = u.jget("id").getStr()
    let stamp = u.jget("created_at").getStr()
    let savedOn = if stamp.len > 0: stamp else: "date unknown"
    if u.jget("report").getBool():
      let title = u.jget("title").getStr()
      let name = if title.len > 0: "\"" & title & "\""
        else: "an earlier report"
      let summary = digests.jget(id).getStr()
      let text = if summary.len > 0:
        "its summary:\n  " & summary.replace("\n", "\n  ")
      else:
        u.jget("text").getStr()
      lines.add("- Report " & name & ", saved " & savedOn &
        " (memory " & id & "): " & text)
    else:
      lines.add("- " & savedOn & ": " & u.jget("text").getStr() &
        " (memory " & id & ")")
  lines.add("Start from this. Name an earlier report and its date when " &
    "you use it, and research only what is missing here or older " &
    "than 30 days.")
  var hasReport = false
  for u in used:
    if u.jget("report").getBool():
      hasReport = true
      break
  if hasReport:
    lines.add("A report's summary here is enough to start from. Call " &
      brainGetTool &
      " for a whole earlier report only when the person asks to compare " &
      "details with it.")
  lines.join("\n")

proc readFirst*(message: string,
    backend: BrainBackend): tuple[calls: seq[JsonNode],
    used: seq[JsonNode], context: string, digests: JsonNode] =
  ## Both searches, what they found, and the prompt block. Empty when
  ## the backend is disconnected and when nothing was found — and a
  ## failed search is skipped, never fatal. With a `get` and a `digest`
  ## on the backend (S1), each earlier report found is read once, at
  ## most `reportReadLimit`, and kept as its digest, with its title and
  ## text refreshed from the whole body; a failed read keeps its search
  ## snippet.
  result = (calls: @[], used: @[], context: "", digests: newJObject())
  if not brainConnected(backend):
    return result
  let about = subject(message)
  # `any` for the subject search, `all` for the targeted one: the first
  # must FIND an earlier report even when the words do not all appear in
  # it (`all` found nothing for "mem0 competitors pricing" against a
  # report that never says "pricing"), which is the reason Python runs a
  # second search at all; the second is a precise lookup (scope + type),
  # so AND is free there. `all_projects` is Engram's Python "all" scope,
  # and it is REQUIRED:
  # a search without a project (or this flag) is refused outright
  # (`expected_project must be a valid non-empty project name`), so the
  # port never names a project it cannot know.
  let asks = @[
    %*{"query": about, "all_projects": true, "limit": subjectLimit,
       "match_mode": "any"},
    %*{"query": about, "all_projects": true, "scope": companyScope,
       "type": reportType, "limit": companyLimit,
       "match_mode": "all"}]
  var seen: seq[string] = @[]
  for args in asks:
    var text = ""
    try:
      text = backend.search(args)
    except CatchableError:
      continue
    except Defect:
      continue
    result.calls.add(%*{"tool": brainSearchTool, "args": args,
                        "output": text, "read_first": true})
    for e in brainEntries(text):
      if e.jget("id").getStr() in seen:
        continue
      seen.add(e.jget("id").getStr())
      let stamped = e.jget("created_at").getStr()
      result.used.add(%*{"id": e.jget("id"), "title": e.jget("title"),
        "text": e.jget("text"),
        "created_at": %(stamped[0 ..< min(10, stamped.len)]),
        "kind": e.jget("kind"), "report": e.jget("report")})
  if result.used.len == 0:
    return result
  if digestReady(backend):
    var read = 0
    for i in 0 ..< result.used.len:
      if not result.used[i].jget("report").getBool():
        continue
      if read >= reportReadLimit:
        break
      inc read
      let id = result.used[i].jget("id").getStr()
      let (body, digest) = readReport(backend, id)
      if digest.len == 0:
        continue
      # The whole report, in place of whatever window of it the search
      # snippet showed: its digest, and its own title and first Summary
      # line. Port of the whole-body refresh in Python's `read_first`.
      result.digests[id] = %digest
      let fullTitle = reportTitle(body)
      if fullTitle.len > 0:
        result.used[i]["title"] = %fullTitle
      let summary = clipText(firstSummaryLine(body))
      if summary.len > 0:
        result.used[i]["text"] = %summary
  result.context = brainContext(result.used, result.digests)
