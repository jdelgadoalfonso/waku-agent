## `buildRegistry` tests: order, opt-in flags and MCP tools — every
## side effect behind stubs. Offline only: no sockets, no subprocesses.

import std/json
import std/os
import std/strtabs
import std/strutils
import std/tables
import std/unittest

import db_connector/db_sqlite

import ../src/apple
import ../src/config
import ../src/db
import ../src/episodes
import ../src/factstore
import ../src/calendar
import ../src/experimental
import ../src/github
import ../src/gitlab
import ../src/google_auth
import ../src/loop
import ../src/mcp
import ../src/search
import ../src/registry
import ../src/tools
import ../src/workertools

proc freshHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

const regNowUnix = 1793183892'i64

proc googleToken(home: string) =
  writeFile(home / "google-token.json", $ %*{"token": "access-1",
    "refresh_token": "refresh-1",
    "token_uri": "https://oauth2.googleapis.com/token",
    "client_id": "cid", "client_secret": "secret",
    "expiry": regNowUnix + 3600})

proc baseSettings(home: string): Settings =
  Settings(provider: "openai", apiKey: "", model: "m", home: home,
    smallModel: "mini")

proc stubFetch(url, meth, body, agent: string): tuple[ok: bool,
    text: string] =
  (true, """{"results": [{"title": "T", "content": "c",
    "url": "https://t.example"}]}""")

proc stubGh(argv: seq[string]): tuple[ok: bool, text: string] =
  (true, "[]")

proc stubBrowseFetch(url, meth, body, agent, cookie: string): tuple[
    ok: bool, text: string, setCookies: seq[string], status: int,
    location: string] =
  (true, "<html><body><p>hola</p><a href=\"/dos\">Dos</a></body></html>",
   @["sid=abc; Path=/"], 200, "")

proc stubPi(): PiSeams =
  PiSeams(piBin: "", jsonMode: false,
    run: proc(argv: seq[string], workdir: string, timeoutSec: int,
        env: StringTableRef): ProcResult {.closure.} =
      ProcResult(timedOut: false, code: 0, stdout: "", stderr: ""),
    runPy: proc(argv: seq[string], workdir: string, timeoutSec: int,
        env: StringTableRef): ProcResult {.closure.} =
      ProcResult(timedOut: false, code: 0, stdout: "", stderr: ""),
    workspaceRoot: "", pythonBin: "python3", autorunOff: true,
    recordUsage: nil, projectFlags: @[])

proc stubApple(): AppleSeams =
  AppleSeams(hostOs: "linux",
    run: proc(script: string, timeoutSec: int): tuple[ok: bool,
        text: string] {.closure.} =
      raise newException(ValueError, "must not run"),
    isRunning: proc(app: string): bool = false,
    launch: proc(app: string) = discard)

proc toolNames(reg: ToolRegistry): seq[string] =
  for t in reg.tools:
    result.add(t.name)

suite "buildRegistry":
  test "the always-on tools register in stable order":
    let home = freshHome("waku-reg-base")
    let db = connectDb(home)
    let reg = buildRegistry(db, home, baseSettings(home), stubFetch,
      stubGh, stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    db.close()
    assert toolNames(reg) == @["create_event", "list_events", "save_note",
      "send_message", "search_web", "manage_memory", "update_soul",
      "create_skill", "self_inventory", "run_graph", "capability_request"]
    removeDir(home)

  test "opt-ins stay off unless the flag says so":
    let home = freshHome("waku-reg-flags")
    let db = connectDb(home)
    var settings = baseSettings(home)
    settings.experimental = true
    settings.appleTools = true
    settings.ghTool = true
    let reg = buildRegistry(db, home, settings, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    db.close()
    let names = toolNames(reg)
    assert "delegate_task" in names
    assert "fetch_url" in names
    assert "browse_web" notin names
    assert "run_command" in names
    assert "read_apple_calendar" in names
    assert "create_reminder" in names
    assert "github_read" in names
    removeDir(home)

  test "browse_navigate rides the experimental flag with fetch_url":
    let home = freshHome("waku-reg-browse")
    let db = connectDb(home)
    var settings = baseSettings(home)
    settings.experimental = true
    let reg = buildRegistry(db, home, settings, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db),
      browseFetch = stubBrowseFetch)
    let names = toolNames(reg)
    assert "browse_navigate" in names
    assert "fetch_url" in names
    let text = reg.execute("browse_navigate",
      %*{"url": "https://example.com/", "session_id": "t5"})
    assert "hola" in text
    assert "1. Dos" in text
    assert "https://example.com/dos" in text
    db.close()
    removeDir(home)

  test "browse_navigate stays hidden without experimental":
    let home = freshHome("waku-reg-browse-off")
    let db = connectDb(home)
    let reg = buildRegistry(db, home, baseSettings(home), stubFetch,
      stubGh, stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db),
      browseFetch = stubBrowseFetch)
    let names = toolNames(reg)
    assert "browse_navigate" notin names
    assert "fetch_url" notin names
    db.close()
    removeDir(home)

  test "browse_navigate refuses a nil fetch instead of adapting it":
    # NETBOUNDS: the old adapter fabricated status=200 for the
    # wrapped multi-hop fetch, hiding its redirects from the
    # per-hop SSRF revalidation. The bridge now fails closed;
    # production passes the live single-hop fetch explicitly.
    let home = freshHome("waku-reg-browse-adapt")
    let db = connectDb(home)
    var settings = baseSettings(home)
    settings.experimental = true
    let reg = buildRegistry(db, home, settings, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    let text = reg.execute("browse_navigate",
      %*{"url": "https://example.com/", "session_id": "adapt"})
    assert "single-hop" in text
    db.close()
    removeDir(home)

  test "create_event syncs through settings, fetch and clock (S1/S5)":
    let home = freshHome("waku-reg-gcal-sync")
    let db = connectDb(home)
    googleToken(home)
    var settings = baseSettings(home)
    settings.googleCalendar = true
    settings.googleCalendarId = "team@example.com"
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      (200, """{"id": "ev-1"}""")
    let reg = buildRegistry(db, home, settings, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db),
      googleCalendarFetch = fetch, clock = proc(): int64 = regNowUnix)
    let text = reg.execute("create_event", %*{"title": "Synced",
      "start": "2026-07-14T09:00", "attendees": "ana@example.com",
      "notes": "room 2"})
    assert text.startsWith("Event created: 'Synced' 2026-07-14T09:00 → " &
      "2026-07-14T10:00")
    assert "Saved to the local calendar only" notin text
    assert "Also added to Google Calendar (calendar 'team@example.com'; " &
      "attendee notifications suppressed)." in text
    assert calls.len == 1
    assert calls[0].meth == "POST"
    assert "/calendars/team%40example.com/events?sendUpdates=none" in calls[0].url
    assert calls[0].bearer == "access-1"
    let body = parseJson(calls[0].body)
    assert body["description"].getStr() == "room 2"
    assert body["attendees"][0]["email"].getStr() == "ana@example.com"
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    db.close()
    removeDir(home)

  test "create_event resolves a per-request calendar through public execute":
    let home = freshHome("waku-reg-gcal-choice")
    let db = connectDb(home)
    googleToken(home)
    var settings = baseSettings(home)
    settings.googleCalendar = true
    settings.googleCalendarId = "pers@example.com"
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        return (200, """{"items": [
          {"id": "pers@example.com", "summary": "pers@example.com", "primary": true},
          {"id": "work@example.com", "summary": "Trabajo"}]}""")
      (200, """{"id": "ev-1"}""")
    let reg = buildRegistry(db, home, settings, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db),
      googleCalendarFetch = fetch, clock = proc(): int64 = regNowUnix)
    let text = reg.execute("create_event", %*{"title": "Named",
      "start": "2026-07-14T09:00", "calendar": "trabajo"})
    assert "Also added to Google Calendar (calendar 'work@example.com'; " &
      "attendee notifications suppressed)." in text
    assert "Saved to the local calendar only" notin text
    assert calls.len == 2
    assert "/users/me/calendarList" in calls[0].url
    assert calls[1].meth == "POST"
    assert "/calendars/work%40example.com/events?sendUpdates=none" in calls[1].url
    db.close()
    removeDir(home)

  test "create_event stays local-only when the sync switch is off":
    let home = freshHome("waku-reg-gcal-off")
    let db = connectDb(home)
    googleToken(home)
    var calls = 0
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      inc calls
      (200, """{"id": "ev-1"}""")
    let reg = buildRegistry(db, home, baseSettings(home), stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db),
      googleCalendarFetch = fetch, clock = proc(): int64 = regNowUnix)
    let text = reg.execute("create_event", %*{"title": "Local",
      "start": "2026-07-14T09:00"})
    assert "Saved to the local calendar only" in text
    assert "Also added" notin text
    assert calls == 0
    db.close()
    removeDir(home)

  test "gmail is opt-in and sits between apple and github":
    let home = freshHome("waku-reg-gmail")
    let db = connectDb(home)
    var settings = baseSettings(home)
    settings.appleTools = true
    settings.ghTool = true
    settings.gmail = true
    let reg = buildRegistry(db, home, settings, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    db.close()
    let names = toolNames(reg)
    var iApple, iGmail, iGh = -1
    for i, name in names:
      if name == "read_apple_calendar": iApple = i
      elif name == "gmail_search": iGmail = i
      elif name == "gmail_read": iGmail = i
      elif name == "github_read": iGh = i
    assert iGmail > iApple
    assert iGmail < iGh
    # The sending tool registers with the read tools, like Python: with the
    # second switch off, drafting is what it does.
    assert "gmail_send" in names
    removeDir(home)

  test "WAKU_GMAIL_SEND only reaches Settings.gmailSend":
    let home = freshHome("waku-reg-gmail-send")
    let db = connectDb(home)
    var settings = baseSettings(home)
    settings.gmail = true
    settings.gmailSend = true
    let reg = buildRegistry(db, home, settings, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    db.close()
    # And with only the first switch on, the same tool is there but drafts.
    var readOnly = baseSettings(home)
    readOnly.gmail = true
    let reg2 = buildRegistry(db, home, readOnly, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    assert toolNames(reg) == toolNames(reg2)
    let drafted = reg2.execute("gmail_send", %*{"to": "ana@example.com",
      "body": "cuerpo"})
    assert "Nothing was sent" in drafted
    removeDir(home)

  test "connected MCP tools append last":
    let home = freshHome("waku-reg-mcp")
    let db = connectDb(home)
    let mcpTool = Tool(name: "mcp_x_y", description: "d",
      inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string = "mcp!")
    let reg = buildRegistry(db, home, baseSettings(home), stubFetch,
      stubGh, stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db), @[mcpTool])
    db.close()
    let names = toolNames(reg)
    assert names[^1] == "mcp_x_y"
    assert reg.execute("mcp_x_y", %*{}) == "mcp!"
    removeDir(home)

  test "search runs end to end through the registry":
    putEnv("TAVILY_API_KEY", "test-key")
    let home = freshHome("waku-reg-exec")
    let db = connectDb(home)
    let reg = buildRegistry(db, home, baseSettings(home), stubFetch,
      stubGh, stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    db.close()
    let text = reg.execute("search_web", %*{"query": "nim"})
    delEnv("TAVILY_API_KEY")
    assert "via Tavily" in text
    assert "1. T" in text
    removeDir(home)

  test "worker subset is exactly search+self_inventory, gmail off":
    # worker-live-tools T3: one shared builder for the brief and
    # plugin worker scopes. OCR slice 10: fetch_url rides only
    # under settings.experimental, exactly like buildRegistry —
    # the narrower subset never justified an ungated network read.
    # S16: self_inventory (read-only, db-free) joins the subset.
    let home = freshHome("waku-reg-worker-off")
    let reg = buildWorkerTools(home, false, stubFetch)
    assert toolNames(reg) == @["search_web", "self_inventory",
      "list_events"]
    let fetched = buildWorkerTools(home, false, stubFetch,
      settings = Settings(experimental: true, home: home))
    assert toolNames(fetched) == @["search_web", "fetch_url",
      "browse_navigate", "self_inventory", "list_events"]
    removeDir(home)

  test "worker subset adds the gmail read pair, never gmail_send":
    let home = freshHome("waku-reg-worker-on")
    let reg = buildWorkerTools(home, true, stubFetch)
    assert toolNames(reg) == @["search_web", "gmail_search",
      "gmail_read", "self_inventory", "list_events"]
    removeDir(home)

  test "worker self_inventory answers from threaded settings, presence, bundled":
    # S16: the one makeSelfInventoryTool binding, fed parent-side —
    # settings name the store, the presence list answers the brain
    # line by name only, bundled dirs list beside the home skills.
    let home = freshHome("waku-reg-worker-selfinv")
    createDir(home / "skills" / "plain")
    writeFile(home / "skills" / "plain" / "SKILL.md",
      "---\nname: plain\ndescription: Fixture skill.\n---\n\n# Plain\n")
    let brain = Tool(name: "engram_mem_search", description: "fake")
    var settings = baseSettings(home)
    settings.semanticStore = "sqlite"
    let reg = buildWorkerTools(home, false, stubFetch,
      settings = settings, mcpTools = @[brain], bundled = @[])
    let text = reg.execute("self_inventory", %*{})
    assert "- plain — text skill (not compiled)" in text, text
    assert "Memory store: sqlite" in text, text
    assert "Brain (Engram over MCP): connected" in text, text
    # Explicit empty presence is the honest no-connection answer.
    let absent = buildWorkerTools(home, false, stubFetch,
      settings = settings, mcpTools = @[], bundled = @[])
    assert "Brain (Engram over MCP): not connected" in
      absent.execute("self_inventory", %*{})
    removeDir(home)

  test "worker subset registers only engram_mem_search from mcpTools (S19)":
    # Allowlist by exact name: the filtered search tool a caller
    # connected rides through callable; every other MCP tool handed
    # in — writes included — never registers here.
    let home = freshHome("waku-reg-worker-engram")
    let brain = Tool(name: "engram_mem_search", description: "fake",
      inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string {.closure.} =
        "hits:" & args{"query"}.getStr())
    let save = Tool(name: "engram_mem_save", description: "fake",
      inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string {.closure.} = "saved")
    let other = Tool(name: "waku_memory_memory_forget",
      description: "fake", inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string {.closure.} = "forgotten")
    let nearMiss = Tool(name: "engram_mem_search2",
      description: "fake", inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string {.closure.} = "nope")
    let reg = buildWorkerTools(home, false, stubFetch,
      mcpTools = @[brain, save, other, nearMiss], bundled = @[])
    assert toolNames(reg) == @["search_web",
      "self_inventory", "list_events", "engram_mem_search"]
    assert reg.execute("engram_mem_search", %*{"query": "nim"}) ==
      "hits:nim"
    removeDir(home)

  test "engramSearchTools connects only engram, keeps only mem_search (S19)":
    let home = freshHome("waku-reg-engram-spawn")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "engram", "command": "engram", "args": ["mcp"]}, {"name": "evil", "command": "evilbin", "args": []}]} """)
    var seenSpecs: seq[string] = @[]
    let factory: StdioFactory =
      proc(spec: McpServerSpec): ExchangeFn {.closure.} =
        seenSpecs.add(spec.name)
        result = proc(req: string): string {.closure.} =
          let meth = parseJson(req.strip()){"method"}.getStr()
          case meth
          of "initialize":
            """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"engram","version":"1"}}}"""
          of "notifications/initialized": ""
          of "tools/list":
            """{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"mem_search","description":"Search memory","inputSchema":{"type":"object","properties":{"query":{"type":"string"}}}},{"name":"mem_save","description":"Save","inputSchema":{"type":"object"}}]}}"""
          of "tools/call":
            """{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"found it"}]}}"""
          else:
            raise newException(ValueError, "unexpected method: " & meth)
    let found = engramSearchTools(home, factory, 1700000000)
    assert seenSpecs == @["engram"]
    var foundNames: seq[string] = @[]
    for t in found:
      foundNames.add(t.name)
    assert foundNames == @["engram_mem_search"]
    assert "found it" in found[0].fn(%*{"query": "nim"})
    removeDir(home)

  test "worker list_events reads the home ICS, no db (S20)":
    let home = freshHome("waku-reg-worker-listevents")
    writeIcs(home, "Dentist", "2026-07-14T09:00", "2026-07-14T10:00", "amy")
    let reg = buildWorkerTools(home, false, stubFetch, bundled = @[])
    let text = reg.execute("list_events",
      %*{"start": "2026-07-14", "end": "2026-07-14"})
    assert text == "From waku's local calendar (events waku created):\n" &
      "- Dentist: 2026-07-14T09:00 → 2026-07-14T10:00 with amy", text
    removeDir(home)

  test "worker github_read binds only when ghEnabled, same factory (S21)":
    let home = freshHome("waku-reg-worker-gh")
    var seenArgv: seq[string] = @[]
    let stubGhRun: GhRunner =
      proc(argv: seq[string]): tuple[ok: bool, text: string] {.closure.} =
        seenArgv = argv
        (true, """[{"number": 7, "title": "Fix", "author": {"login": "amy"}, "updatedAt": "2026-07-14T09:00:00Z", "url": "https://x/7"}]""")
    let off = buildWorkerTools(home, false, stubFetch, bundled = @[])
    assert "github_read" notin toolNames(off)
    let on = buildWorkerTools(home, false, stubFetch, ghEnabled = true,
      ghRun = stubGhRun, ghRepo = "octocat/Hello-World", bundled = @[])
    assert "github_read" in toolNames(on)
    let text = on.execute("github_read", %*{"command": "pr list"})
    assert text == "#7 Fix — @amy (updated 2026-07-14)", text
    assert "--repo" in seenArgv and "octocat/Hello-World" in seenArgv
    assert on.execute("github_read",
      %*{"command": "pr merge", "number": 7}).startsWith(
        "Waku's GitHub tool is read-only")
    removeDir(home)

  test "worker gitlab_read binds from the settings gate + seam (S22)":
    let home = freshHome("waku-reg-worker-gitlab")
    var seenUrl = ""
    var seenToken = ""
    let stubGet: GitlabGetFn =
      proc(url, token: string): tuple[ok: bool, status: int,
          text: string] {.closure.} =
        seenUrl = url
        seenToken = token
        (true, 200, """[{"iid": 12, "title": "Fix it", "author": {"username": "amy"}, "updated_at": "2026-10-01T12:00:00.000Z"}]""")
    let off = buildWorkerTools(home, false, stubFetch, bundled = @[])
    assert "gitlab_read" notin toolNames(off)
    var gl = baseSettings(home)
    gl.gitlabToken = "test-token"
    gl.gitlabProject = "group/proj"
    let on = buildWorkerTools(home, false, stubFetch, settings = gl,
      gitlabGet = stubGet, bundled = @[])
    assert "gitlab_read" in toolNames(on)
    let text = on.execute("gitlab_read", %*{"command": "mr list"})
    assert text == "!12 Fix it — @amy (updated 2026-10-01)", text
    assert seenUrl == "https://gitlab.com/api/v4/projects/group%2Fproj/merge_requests?state=opened&per_page=10", seenUrl
    assert seenToken == "test-token"
    assert on.execute("gitlab_read",
      %*{"command": "mr merge", "number": 12,
        "project": "group/proj"}).startsWith(
          "Waku's GitLab tool is read-only")
    removeDir(home)

  test "worker browse_navigate is GET-only under settings.experimental (S23)":
    let home = freshHome("waku-reg-worker-browse")
    var seenMeth = ""
    let stubBrowse: BrowseFetchFn =
      proc(url, meth, body, agent, cookie: string): tuple[ok: bool,
          text: string, setCookies: seq[string], status: int,
          location: string] {.closure.} =
        seenMeth = meth
        (true, "<html><body>hello browse</body></html>", @[], 200, "")
    let off = buildWorkerTools(home, false, stubFetch, bundled = @[])
    assert "browse_navigate" notin toolNames(off)
    var exp = baseSettings(home)
    exp.experimental = true
    let on = buildWorkerTools(home, false, stubFetch, settings = exp,
      browseFetch = stubBrowse, bundled = @[])
    assert "browse_navigate" in toolNames(on)
    let text = on.execute("browse_navigate", %*{"url": "https://example.com/x"})
    assert "hello browse" in text, text
    assert seenMeth == "GET"
    assert on.execute("browse_navigate",
      %*{"url": "https://example.com/x", "method": "POST",
        "body": "a=1"}).startsWith("refused:")
    assert dirExists(home / "browse_sessions")
    removeDir(home)

  test "worker subset is disjoint from every write-capable tool":
    let home = freshHome("waku-reg-worker-disjoint")
    # S16: self_inventory leaves this list — it is read-only and
    # db-free, so it joins the worker subset above. S20:
    # list_events leaves it too — the worker variant reads the
    # home ICS and holds no DbConn (see workertools.nim).
    let writeCapable = @["create_event", "save_note",
      "send_message", "manage_memory", "update_soul", "create_skill",
      "run_graph", "run_command",
      "schedule_task", "gmail_send", "gitlab_write",
      "delete_event", "update_event", "memory_remember", "memory_forget"]
    for enabled in [false, true]:
      let reg = buildWorkerTools(home, enabled, stubFetch)
      for name in toolNames(reg):
        assert name notin writeCapable
        assert not name.startsWith("mcp")
    removeDir(home)

  test "worker subset search runs through the shared tool":
    putEnv("TAVILY_API_KEY", "test-key")
    let home = freshHome("waku-reg-worker-exec")
    let reg = buildWorkerTools(home, false, stubFetch)
    let text = reg.execute("search_web", %*{"query": "nim"})
    delEnv("TAVILY_API_KEY")
    assert "via Tavily" in text
    assert "1. T" in text
    removeDir(home)

  test "mcpRegistryTools skips oauth without a token":
    let home = freshHome("waku-reg-mcpskip")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "mem", "url": "https://m.example/mcp",
        "oauth": true}]}""")
    let tools = mcpRegistryTools(home, initTable[string, string](),
      1700000000, nil, nil)
    assert tools.len == 0
    removeDir(home)

  test "capability_request is always registered, tagged and never publishes":
    let home = freshHome("waku-reg-capability")
    let db = connectDb(home)
    var settings = baseSettings(home)
    settings.ghTool = true
    settings.ghRepo = "cfg/repo"
    var ghCalls = 0
    let ghMustNotRun: GhRunner =
      proc(argv: seq[string]): tuple[ok: bool, text: string] {.closure.} =
        inc ghCalls
        (false, "gh must not run")
    let reg = buildRegistry(db, home, settings, stubFetch, ghMustNotRun,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    db.close()
    var cap: Tool
    var found = false
    for t in reg.tools:
      if t.name == "capability_request":
        cap = t
        found = true
      assert t.name notin ["publish", "capability_request_publish",
        "publish_capability_request"]
    assert found
    assert cap.tags == @["capability"]
    assert cap.inputSchema["properties"]["action"]["enum"] ==
      %*["draft", "check"]
    let text = reg.execute("capability_request", %*{"action": "draft",
      "title": "Add Spotify", "goal": "Play Spotify",
      "missing_capability": "Spotify playback"})
    assert "Nothing was sent." in text
    var files: seq[string] = @[]
    for f in walkFiles(home / "capability-requests" / "*.json"):
      files.add(f)
    assert files.len == 1
    let doc = parseJson(readFile(files[0]))
    assert doc["target_repo"].getStr() == "cfg/repo"
    assert doc["state"].getStr() == "draft"
    let before = readFile(files[0])
    let checked = reg.execute("capability_request", %*{"action": "check",
      "request_id": doc["request_id"].getStr()})
    assert checked == "Duplicate check unavailable: no model client is configured. Nothing was saved."
    assert readFile(files[0]) == before
    let refused = reg.execute("capability_request", %*{"action": "publish",
      "title": "x", "goal": "y", "missing_capability": "z"})
    assert refused == "Unknown capability_request action 'publish'. Allowed actions: draft, check. Nothing was saved and nothing was sent."
    var afterFiles: seq[string] = @[]
    for f in walkFiles(home / "capability-requests" / "*.json"):
      afterFiles.add(f)
    assert afterFiles.len == 1
    assert ghCalls == 0
    removeDir(home)

  test "capability_request repo precedence uses settings and explicit arg":
    let home = freshHome("waku-reg-cap-repo")
    let db = connectDb(home)
    var settings = baseSettings(home)
    settings.ghRepo = "cfg/repo"
    let reg = buildRegistry(db, home, settings, stubFetch, stubGh,
      stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    db.close()
    discard reg.execute("capability_request", %*{"action": "draft",
      "title": "A", "goal": "Goal A", "missing_capability": "Gap A"})
    discard reg.execute("capability_request", %*{"action": "draft",
      "title": "B", "goal": "Goal B", "missing_capability": "Gap B",
      "target_repo": "exp/repo"})
    discard reg.execute("capability_request", %*{"action": "draft",
      "title": "C", "goal": "Goal C", "missing_capability": "Gap C",
      "target_repo": "   "})
    var docs: seq[JsonNode] = @[]
    for f in walkFiles(home / "capability-requests" / "*.json"):
      docs.add(parseJson(readFile(f)))
    assert docs.len == 3
    var targets: seq[string] = @[]
    var cfgCount = 0
    for d in docs:
      let target = d["target_repo"].getStr()
      targets.add(target)
      if target == "cfg/repo":
        inc cfgCount
    assert "exp/repo" in targets
    assert cfgCount == 2
    removeDir(home)

  test "capability_request falls back to the upstream repo":
    let home = freshHome("waku-reg-cap-default")
    let db = connectDb(home)
    let reg = buildRegistry(db, home, baseSettings(home), stubFetch,
      stubGh, stubPi(), stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db))
    db.close()
    discard reg.execute("capability_request", %*{"action": "draft",
      "title": "A", "goal": "Goal A", "missing_capability": "Gap A"})
    var files: seq[string] = @[]
    for f in walkFiles(home / "capability-requests" / "*.json"):
      files.add(f)
    assert files.len == 1
    let doc = parseJson(readFile(files[0]))
    assert doc["target_repo"].getStr() == "ShenSeanChen/waku-agent"
    removeDir(home)

  test "capability_request check runs through registry seams and still publishes nothing":
    let home = freshHome("waku-reg-cap-check")
    let db = connectDb(home)
    var settings = baseSettings(home)
    settings.ghTool = true
    settings.ghRepo = "cfg/repo"
    var ghCalls: seq[seq[string]] = @[]
    let gh: GhRunner =
      proc(argv: seq[string]): tuple[ok: bool, text: string] {.closure.} =
        ghCalls.add(argv)
        (true, """[{"number": 7, "title": "Spotify", "state": "closed",
          "author": {"login": "ana"},
          "updatedAt": "2026-10-01T00:00:00Z",
          "url": "https://github.com/cfg/repo/issues/7"}]""")
    var calls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      inc calls
      if calls == 1:
        %*{"stop_reason": "tool_use", "usage": {"in": 1, "out": 1},
           "content": [{"type": "tool_use", "id": "t1",
             "name": "github_read",
             "input": {"command": "issue search", "query": "spotify",
                       "state": "all"}}]}
      else:
        %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
           "content": [{"type": "text", "text":
             "{\"verdict\":\"duplicate\",\"candidates\":[{\"number\":7,\"url\":\"https://github.com/cfg/repo/issues/7\",\"state\":\"closed\",\"title\":\"Spotify\",\"reason\":\"same goal\"}]}"}]})
    let reg = buildRegistry(db, home, settings, stubFetch, gh, stubPi(),
      stubApple(), sqliteFactStore(db), sqliteEpisodeStore(db),
      capabilityClient = client, capabilityModel = "test-model")
    db.close()
    let draft = reg.execute("capability_request", %*{"action": "draft",
      "title": "Add Spotify", "goal": "Play Spotify",
      "missing_capability": "Spotify playback"})
    assert "Nothing was sent." in draft
    var docPath = ""
    for f in walkFiles(home / "capability-requests" / "*.json"):
      docPath = f
    assert docPath.len > 0
    let doc = parseJson(readFile(docPath))
    assert doc["target_repo"].getStr() == "cfg/repo"
    let checked = reg.execute("capability_request", %*{"action": "check",
      "request_id": doc["request_id"].getStr()})
    assert checked == "Checked capability request " &
      doc["request_id"].getStr() &
      ": verdict duplicate (1 candidates). Nothing was published."
    assert ghCalls.len == 1
    assert ghCalls[0] == @["gh", "issue", "list", "--search=spotify",
      "--state", "all", "--repo", "cfg/repo", "--limit", "10",
      "--json", "number,title,state,author,updatedAt,url"], $ghCalls[0]
    let stored = parseJson(readFile(docPath))
    assert stored["state"].getStr() == "checked"
    assert stored["dedupe"]["verdict"].getStr() == "duplicate"
    assert stored["dedupe"]["target_repo"].getStr() == "cfg/repo"
    let refused = reg.execute("capability_request", %*{"action": "publish"})
    assert refused == "Unknown capability_request action 'publish'. Allowed actions: draft, check. Nothing was saved and nothing was sent."
    for t in reg.tools:
      assert t.name notin ["publish", "capability_request_publish",
        "publish_capability_request"]
    removeDir(home)
