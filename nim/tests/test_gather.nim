## T2 (worker-live-tools): the gather live tool producer.
##
## The scan operations emit one sanitized `tool` event per real call
## — `{tool, duration_ms, ok}` and nothing else, measured around the
## call and notified after it returns, like `loop.nim`. GitHub and
## GitLab emit per invocation inside their list scans; web emits once
## around its search call in the scan node. Calendar, memory and
## synthesis emit nothing. A nil observer emits nothing and every
## scan reads byte-identical to before.

import std/[json, strutils, unicode, unittest]

import ../src/gather
import ../src/github
import ../src/gitlab
import ../src/graph/engine

type EventLog = ref object
  kinds: seq[string]
  items: seq[JsonNode]

proc collector(log: EventLog): Observer =
  result = proc(kind: string, ev: JsonNode) {.closure.} =
    log.kinds.add(kind)
    log.items.add(copy(ev))

proc toolEvents(log: EventLog): seq[JsonNode] =
  for i, kind in log.kinds:
    if kind == "tool":
      result.add(log.items[i])

proc assertToolShape(ev: JsonNode, tool: string, ok: bool) =
  ## The source payload: exactly the sanitizer's allowlist, a real
  ## measured duration, and none of the poison a scan touches.
  ## B4 pin moved: a succeeded call carries its text as a capped
  ## `output` excerpt (the judge's evidence); a failed call carries
  ## none, keeping the old three-key shape and its poison pins.
  assert ev["tool"].getStr() == tool
  assert ev["ok"].getBool() == ok
  assert ev["duration_ms"].kind == JInt
  assert ev["duration_ms"].getInt() >= 0
  assert not ev.hasKey("args")
  if ok:
    assert ev.hasKey("output")
    assert ev["output"].kind == JString
    assert ev["output"].getStr().toRunes.len <= 4000
  else:
    assert not ev.hasKey("output")
  assert not ev.hasKey("argv")
  assert not ev.hasKey("url")
  assert not ev.hasKey("token")
  assert not ev.hasKey("command")

proc gatherWithWeb(webText: string, log: EventLog): JsonNode =
  let g = buildGatherGraph(
    githubFn = proc(): JsonNode =
      %*{"gh_text": "", "gh_open_prs": 0, "gh_open_issues": 0},
    webFn = proc(): string = webText,
    calendarFn = proc(): JsonNode =
      %*{"cal_text": "(no calendar)", "cal_event_count": 0},
    memoryFn = proc(): string = "(nothing relevant)",
    synthFn = proc(s: JsonNode): string = "digest",
    draftFn = proc(s: JsonNode): string = "")
  result = newJObject()
  discard runGraph(g, result, collector(log))

suite "T2 gather live tool producer: web":
  test "a web success string emits one search_web ok=true event":
    let log = EventLog(kinds: @[], items: @[])
    let state = gatherWithWeb(
      "Web results for 'waku-agent' (via Tavily):\n1. A hit", log)
    assert state["web_text"].getStr().startsWith("Web results for")
    let events = toolEvents(log)
    # Exactly one: calendar, memory and synthesize emit nothing.
    assert events.len == 1
    assertToolShape(events[0], "search_web", true)
    assert events[0]["output"].getStr() ==
      "Web results for 'waku-agent' (via Tavily):\n1. A hit"
    # The engine tags node events with node= on the way through; the
    # source payload itself carries the allowlist plus the excerpt.
    assert events[0].len == 5
    assert events[0]["node"].getStr() == "scan_web"

  test "a web failure string emits search_web ok=false":
    let log = EventLog(kinds: @[], items: @[])
    let state = gatherWithWeb(
      "Web search failed (transport). Answer from what you know, or " &
      "ask the user.", log)
    assert state["web_text"].getStr().startsWith("Web search failed")
    let events = toolEvents(log)
    assert events.len == 1
    assertToolShape(events[0], "search_web", false)

  test "a web no-results string emits search_web ok=false and no output":
    # B12: search.nim's blocked/empty answers are failures too, not
    # successes with empty hits. Both exact forms read ok=false, and a
    # failed call still carries no output excerpt.
    for webText in [
        "No results — DuckDuckGo's free endpoint often blocks automated " &
          "requests. For reliable search set a free TAVILY_API_KEY.",
        "No results found. Try a more specific query."]:
      let log = EventLog(kinds: @[], items: @[])
      let state = gatherWithWeb(webText, log)
      assert state["web_text"].getStr() == webText
      let events = toolEvents(log)
      assert events.len == 1
      assertToolShape(events[0], "search_web", false)
      assert not events[0].hasKey("output")

  test "a raising web fn collapses via safeScan and emits nothing":
    # Notify happens after the call returns; a call that raised never
    # returned, so no event — and the honest unavailable text is
    # today's safeScan collapse, unchanged.
    let log = EventLog(kinds: @[], items: @[])
    let g = buildGatherGraph(
      githubFn = proc(): JsonNode =
        %*{"gh_text": "", "gh_open_prs": 0, "gh_open_issues": 0},
      webFn = proc(): string =
        raise newException(ValueError, "boom"),
      calendarFn = proc(): JsonNode =
        %*{"cal_text": "(no calendar)", "cal_event_count": 0},
      memoryFn = proc(): string = "(nothing relevant)",
      synthFn = proc(s: JsonNode): string = "digest",
      draftFn = proc(s: JsonNode): string = "")
    var state = newJObject()
    discard runGraph(g, state, collector(log))
    assert state["web_text"].getStr() == "unavailable (ValueError: boom)"
    assert toolEvents(log).len == 0

const prRows = """[{"number":7,"title":"Fix the leak","author":{"login":"ana"},"updatedAt":"2026-12-10T01:02:03Z","url":"https://example.invalid/pr/7"}]"""
const mrRows = """[{"iid":12,"title":"Speed up sync","author":{"username":"bo"},"updated_at":"2026-12-10T01:02:03Z"}]"""

proc stubGhOk(): GhRunner =
  result = proc(argv: seq[string]): tuple[ok: bool, text: string] {.closure.} =
    if argv[1] == "pr": (true, prRows) else: (true, "[]")

proc stubGlOk(): GitlabGetFn =
  result = proc(url, token: string): tuple[ok: bool, status: int,
      text: string] {.closure.} =
    if "merge_requests" in url: (true, 200, mrRows) else: (true, 200, "[]")

proc assertExactToolKeys(ev: JsonNode) =
  ## Poison check at the source: a binder-emitted payload carries
  ## exactly the allowlist — no argv, URL or token rode along. B4:
  ## a succeeded call adds only the capped `output` excerpt; a
  ## failed call keeps the old exact three keys.
  if ev["ok"].getBool():
    assert ev.len == 4
    assert ev.hasKey("output")
  else:
    assert ev.len == 3
    assert not ev.hasKey("output")
  assert ev.hasKey("tool") and ev.hasKey("duration_ms") and ev.hasKey("ok")

suite "T2 gather live tool producer: github":
  test "success emits one github_read ok=true per invocation":
    let log = EventLog(kinds: @[], items: @[])
    let state = githubBinder("octo/repo", stubGhOk(), collector(log))()
    assert state["gh_open_prs"].getInt() == 1
    assert state["gh_open_issues"].getInt() == 0
    let events = toolEvents(log)
    assert events.len == 2
    for ev in events:
      assertToolShape(ev, "github_read", true)
      assertExactToolKeys(ev)
      assert "octo/repo" notin $ev
    # B4: the excerpt is the formatted text the synthesizer saw.
    assert "#7" in events[0]["output"].getStr()
    assert "Fix the leak" in events[0]["output"].getStr()
    assert events[1]["output"].getStr() == "(none open)"

  test "ran=false emits ok=false and keeps the unavailable text":
    let log = EventLog(kinds: @[], items: @[])
    let failing: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      (false, "gh auth required: run `gh auth login`")
    let state = githubBinder("octo/repo", failing, collector(log))()
    assert state["gh_open_prs"].getInt() == 0
    assert state["gh_open_issues"].getInt() == 0
    assert "unavailable" in state["gh_text"].getStr()
    assert "gh auth required" in state["gh_text"].getStr()
    let events = toolEvents(log)
    assert events.len == 2
    for ev in events:
      assertToolShape(ev, "github_read", false)
      assertExactToolKeys(ev)
      assert "gh auth required" notin $ev

  test "bad JSON emits ok=false and keeps the unavailable text":
    let log = EventLog(kinds: @[], items: @[])
    let gibberish: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      (true, "not json at all")
    let state = githubBinder("octo/repo", gibberish, collector(log))()
    assert state["gh_open_prs"].getInt() == 0
    assert "not JSON" in state["gh_text"].getStr()
    let events = toolEvents(log)
    assert events.len == 2
    for ev in events:
      assertToolShape(ev, "github_read", false)
      assertExactToolKeys(ev)

  test "non-array JSON emits ok=false and keeps the unavailable text":
    let log = EventLog(kinds: @[], items: @[])
    let objectRows: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      (true, "{\"number\":7}")
    let state = githubBinder("octo/repo", objectRows, collector(log))()
    assert state["gh_open_prs"].getInt() == 0
    assert "was not a list" in state["gh_text"].getStr()
    let events = toolEvents(log)
    assert events.len == 2
    for ev in events:
      assertToolShape(ev, "github_read", false)
      assertExactToolKeys(ev)

  test "an argv refusal never invokes run and emits nothing":
    let log = EventLog(kinds: @[], items: @[])
    var calls = 0
    let run: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      inc calls
      (true, "[]")
    let (count, text) = ghListScan(run, "pr merge", "octo/repo",
      collector(log))
    assert count == 0
    assert text.startsWith("unavailable (")
    assert calls == 0
    assert toolEvents(log).len == 0

suite "T2 gather live tool producer: gitlab":
  test "reached 200 parseable emits one gitlab_read ok=true per get":
    let log = EventLog(kinds: @[], items: @[])
    let state = gitlabBinder("https://gitlab.example.com/", "sekret-token",
      "group/proj", stubGlOk(), collector(log))()
    assert state["gl_mr_open"].getInt() == 1
    assert state["gl_issue_open"].getInt() == 0
    let events = toolEvents(log)
    assert events.len == 2
    for ev in events:
      assertToolShape(ev, "gitlab_read", true)
      assertExactToolKeys(ev)
      assert "sekret-token" notin $ev
      assert "gitlab.example.com" notin $ev
    # B4: the excerpt is the formatted text the synthesizer saw.
    assert "!12" in events[0]["output"].getStr()
    assert "Speed up sync" in events[0]["output"].getStr()
    assert events[1]["output"].getStr() == "(none open)"

  test "unreachable emits ok=false and keeps the unavailable text":
    let log = EventLog(kinds: @[], items: @[])
    let down: GitlabGetFn = proc(url, token: string): tuple[ok: bool,
        status: int, text: string] {.closure.} =
      (false, 0, "connection refused")
    let state = gitlabBinder("https://gitlab.example.com/", "sekret-token",
      "group/proj", down, collector(log))()
    assert state["gl_mr_open"].getInt() == 0
    assert "unavailable" in state["gl_text"].getStr()
    assert "sekret-token" notin state["gl_text"].getStr()
    let events = toolEvents(log)
    assert events.len == 2
    for ev in events:
      assertToolShape(ev, "gitlab_read", false)
      assertExactToolKeys(ev)
      assert "sekret-token" notin $ev
      assert "connection refused" notin $ev

  test "non-2xx emits ok=false and keeps the HTTP status text":
    let log = EventLog(kinds: @[], items: @[])
    let failing: GitlabGetFn = proc(url, token: string): tuple[ok: bool,
        status: int, text: string] {.closure.} =
      (true, 401, "{\"message\":\"bad token sekret-token\"}")
    let state = gitlabBinder("https://gitlab.example.com/", "sekret-token",
      "group/proj", failing, collector(log))()
    assert state["gl_mr_open"].getInt() == 0
    assert "HTTP 401" in state["gl_text"].getStr()
    let events = toolEvents(log)
    assert events.len == 2
    for ev in events:
      assertToolShape(ev, "gitlab_read", false)
      assertExactToolKeys(ev)
      assert "sekret-token" notin $ev

  test "unparseable and non-array bodies emit ok=false":
    for body in ["not json at all", "{\"iid\":12}"]:
      let log = EventLog(kinds: @[], items: @[])
      let bad: GitlabGetFn = proc(url, token: string): tuple[ok: bool,
          status: int, text: string] {.closure.} =
        (true, 200, body)
      let state = gitlabBinder("https://gitlab.example.com/",
        "sekret-token", "group/proj", bad, collector(log))()
      assert state["gl_mr_open"].getInt() == 0
      assert "unavailable" in state["gl_text"].getStr()
      let events = toolEvents(log)
      assert events.len == 2
      for ev in events:
        assertToolShape(ev, "gitlab_read", false)
        assertExactToolKeys(ev)

  test "an endpoint refusal never calls get and emits nothing":
    let log = EventLog(kinds: @[], items: @[])
    let get: GitlabGetFn = proc(url, token: string): tuple[ok: bool,
        status: int, text: string] {.closure.} =
      (true, 200, "[]")
    let (count, text) = glListScan(get, "https://gitlab.example.com/",
      "sekret-token", "bogus command", "group/proj", collector(log))
    assert count == 0
    assert text.startsWith("unavailable (")
    assert toolEvents(log).len == 0

suite "T2 gather live tool producer: nil observer":
  test "no observer keeps the github and gitlab states byte-identical":
    # The default every existing caller runs under: same digest with
    # and without a collector — emitting is purely additive.
    assert githubBinder("octo/repo", stubGhOk())() ==
      githubBinder("octo/repo", stubGhOk(), nil)()
    assert gitlabBinder("https://gitlab.example.com/", "sekret-token",
        "group/proj", stubGlOk())() ==
      gitlabBinder("https://gitlab.example.com/", "sekret-token",
        "group/proj", stubGlOk(), nil)()
    let (ghCount, ghText) = ghListScan(stubGhOk(), "pr list", "octo/repo")
    assert ghCount == 1 and "Fix the leak" in ghText
    let (glCount, glText) = glListScan(stubGlOk(),
      "https://gitlab.example.com/", "sekret-token", "mr list", "group/proj")
    assert glCount == 1 and "Speed up sync" in glText

suite "B4 gather excerpt cap":
  test "a huge web answer rides capped at 4000 runes + flag, ok unchanged":
    let log = EventLog(kinds: @[], items: @[])
    discard gatherWithWeb(repeat($Rune(0xE1), 4500) & "SECRET", log)
    let events = toolEvents(log)
    assert events.len == 1
    assertToolShape(events[0], "search_web", true)
    assert events[0]["output"].getStr().toRunes.len == 4000
    assert events[0]["output_truncated"].getBool() == true
    assert "SECRET" notin events[0]["output"].getStr()

  test "a huge gh title rides capped at 4000 runes + flag, ok unchanged":
    let log = EventLog(kinds: @[], items: @[])
    let rows = %*[{"number": 7, "title": repeat($Rune(0xE1), 4500) & "SECRET",
      "author": {"login": "ana"}, "updatedAt": "2026-12-10T01:02:03Z"}]
    let body = $rows
    let run: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      (true, body)
    let (count, text) = ghListScan(run, "pr list", "octo/repo",
      collector(log))
    assert count == 1
    assert "#7" in text
    let events = toolEvents(log)
    assert events.len == 1
    assertToolShape(events[0], "github_read", true)
    assert events[0]["output"].getStr().toRunes.len == 4000
    assert events[0]["output_truncated"].getBool() == true
    assert "SECRET" notin events[0]["output"].getStr()
