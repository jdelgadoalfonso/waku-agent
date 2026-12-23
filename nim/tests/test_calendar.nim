## Phase 2b tests: local calendar tools against a real temp state.db.
## Offline only: temp homes under getTempDir(), no network.

import std/json
import std/os
import std/sequtils
import std/strutils
import std/unittest

import db_connector/db_sqlite

import ../src/calendar
import ../src/db
import ../src/google_auth
import ../src/google_calendar
import ../src/tools

proc freshDb(name: string): tuple[home: string, db: DbConn] =
  let home = getTempDir() / name
  if dirExists(home):
    removeDir(home)
  result = (home, connectDb(home))

suite "phase 2b create_event":
  test "creates the row, the ICS, and the exact message":
    let (home, db) = freshDb("waku-cal-create")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00", "",
                             "amy", "bring card")
    assert msg == "Event created: 'Dentist' 2026-07-14T09:00 → 2026-07-14T10:00" &
      " with amy. Saved to the local calendar only (" & home / "calendar.ics" & ")." &
      " Not synced to Google Calendar or any other calendar app; import the ICS " &
      "manually: open " & home / "calendar.ics" & "."
    assert "WAKU_GOOGLE_CALENDAR" notin msg
    assert "WAKU_APPLE_CALENDAR" notin msg
    assert "Saved to the local calendar only" in msg
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    let ics = readFile(home / "calendar.ics")
    assert "BEGIN:VCALENDAR" in ics
    assert "SUMMARY:Dentist" in ics
    assert "DTSTART:20260714T090000" in ics
    assert "DTEND:20260714T100000" in ics
    assert "DESCRIPTION:attendees: amy" in ics
    assert ics.endsWith("END:VCALENDAR\n")
    db.close()
    removeDir(home)

  test "missing title or start returns the recoverable message":
    let (home, db) = freshDb("waku-cal-guard")
    assert db.createEvent(home, "", "2026-07-14T09:00").startsWith(
      "create_event needs at least a title and a start time")
    assert db.createEvent(home, "X", "").startsWith(
      "create_event needs at least a title and a start time")
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "0"
    db.close()
    removeDir(home)

  test "same title+start is not duplicated":
    let (home, db) = freshDb("waku-cal-idem")
    discard db.createEvent(home, "Standup", "2026-07-14T09:00")
    assert db.createEvent(home, "Standup", "2026-07-14T09:00") ==
      "Event 'Standup' at 2026-07-14T09:00 already exists (not duplicated)."
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    db.close()
    removeDir(home)

  test "explicit end is kept, seconds are normalized away":
    let (home, db) = freshDb("waku-cal-end")
    let msg = db.createEvent(home, "Lunch", "2026-07-11T17:00:00",
                             "2026-07-11T18:30:00")
    assert "2026-07-11T17:00 → 2026-07-11T18:30" in msg
    db.close()
    removeDir(home)

suite "phase 2b list_events":
  test "windows, limits and formats match":
    let (home, db) = freshDb("waku-cal-list")
    discard db.createEvent(home, "Old", "2026-07-01T09:00")
    discard db.createEvent(home, "Mid", "2026-07-10T09:00", "", "bob", "")
    discard db.createEvent(home, "New", "2026-07-20T09:00")
    let one = db.listEventsLocal("2026-07-10", "2026-07-10")
    assert one == "From waku's local calendar (events waku created):\n" &
      "- Mid: 2026-07-10T09:00 → 2026-07-10T10:00 with bob"
    assert db.localEvents("", "", 2).splitLines().len == 2
    db.close()
    removeDir(home)

  test "empty calendar names the checked source":
    let (home, db) = freshDb("waku-cal-empty")
    assert db.listEventsLocal() ==
      "No events found. Checked: waku's local calendar."
    assert db.listEventsLocal("2026-07-01", "2026-07-31") ==
      "No events found between 2026-07-01 and 2026-07-31. Checked: waku's local calendar."
    db.close()
    removeDir(home)

suite "phase 2b registry wiring":
  test "create_event description is local-only and points to capability_request":
    let (home, db) = freshDb("waku-cal-desc")
    let desc = makeCreateEventTool(db, home).description
    assert "local calendar only" in desc
    assert "never writes to Google Calendar" in desc
    assert "capability_request" in desc
    assert "WAKU_GOOGLE_CALENDAR" notin desc
    db.close()
    removeDir(home)

  test "tools run through the registry with JSON args":
    let (home, db) = freshDb("waku-cal-reg")
    var reg: ToolRegistry
    reg.register(makeCreateEventTool(db, home))
    reg.register(makeListEventsTool(db))
    assert reg.execute("create_event",
      %*{"title": "Dentist", "start": "2026-07-14T09:00"}).startsWith(
      "Event created: 'Dentist'")
    assert "Dentist" in reg.execute("list_events", %*{})
    assert reg.execute("create_event", %*{"title": "X"}).startsWith(
      "create_event needs at least")
    db.close()
    removeDir(home)

suite "slice 2 Google Calendar sync on create_event":
  const nowUnix = 1793183892'i64

  proc googleToken(home: string) =
    writeFile(home / "google-token.json", $ %*{"token": "access-1",
      "refresh_token": "refresh-1",
      "token_uri": "https://oauth2.googleapis.com/token",
      "client_id": "cid", "client_secret": "secret",
      "expiry": nowUnix + 3600})

  test "disabled keeps the slice-1 local-only string and never calls fetch":
    let (home, db) = freshDb("waku-cal-gcal-off")
    googleToken(home)
    var calls = 0
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      inc calls
      (200, """{"id": "ev-1"}""")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00", "", "", "",
      enabled = false, calendarId = "team@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix, calendarChoice = "Trabajo")
    assert "Saved to the local calendar only" in msg
    assert "Also added" notin msg
    assert calls == 0
    db.close()
    removeDir(home)

  test "enabled + 2xx appends Python's success sentence without the marker":
    let (home, db) = freshDb("waku-cal-gcal-ok")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      (200, """{"id": "ev-1"}""")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00", "",
      "Alice <alice@example.com>, bob@example.com", "bring card",
      enabled = true, calendarId = "team@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix)
    assert msg == "Event created: 'Dentist' 2026-07-14T09:00 → 2026-07-14T10:00" &
      " with Alice <alice@example.com>, bob@example.com. Saved to the local" &
      " calendar (" & home / "calendar.ics" & "). Also added to Google Calendar" &
      " (calendar 'team@example.com'; attendee notifications suppressed)."
    assert "Saved to the local calendar only" notin msg
    assert calls.len == 1
    assert calls[0].meth == "POST"
    assert "/calendars/team%40example.com/events?sendUpdates=none" in calls[0].url
    assert calls[0].bearer == "access-1"
    let body = parseJson(calls[0].body)
    assert body["start"]["dateTime"].getStr() == "2026-07-14T09:00:00+02:00"
    assert body["end"]["dateTime"].getStr() == "2026-07-14T10:00:00+02:00"
    assert body["description"].getStr() == "bring card"
    assert body["attendees"].len == 2
    assert body["attendees"][0]["email"].getStr() == "alice@example.com"
    assert body["attendees"][1]["email"].getStr() == "bob@example.com"
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled resolves a named calendar and inserts into the resolved ID":
    let (home, db) = freshDb("waku-cal-gcal-choice")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        return (200, """{"items": [
          {"id": "pers@example.com", "summary": "pers@example.com", "primary": true},
          {"id": "work@example.com", "summary": "Trabajo"}]}""")
      (200, """{"id": "ev-1"}""")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "pers@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix, calendarChoice = "Trabajo")
    assert msg.endsWith("Saved to the local calendar (" & home / "calendar.ics" &
      "). Also added to Google Calendar (calendar 'work@example.com'; " &
      "attendee notifications suppressed).")
    assert "Saved to the local calendar only" notin msg
    assert calls.len == 2
    assert calls[0].meth == "GET"
    assert "/users/me/calendarList" in calls[0].url
    assert calls[0].bearer == "access-1"
    assert calls[1].meth == "POST"
    assert calls[1].url == insertEventUrl("work@example.com")
    assert calls[1].bearer == "access-1"
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled resolves a listed email-like ID by exact id":
    let (home, db) = freshDb("waku-cal-gcal-choice-id")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        return (200, """{"items": [
          {"id": "pers@example.com", "summary": "pers@example.com", "primary": true},
          {"id": "work@example.com", "summary": "Trabajo"}]}""")
      (200, """{"id": "ev-1"}""")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "pers@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix, calendarChoice = "WORK@EXAMPLE.COM")
    assert msg.endsWith("Saved to the local calendar (" & home / "calendar.ics" &
      "). Also added to Google Calendar (calendar 'work@example.com'; " &
      "attendee notifications suppressed).")
    assert "Saved to the local calendar only" notin msg
    assert calls.len == 2
    assert calls[0].meth == "GET"
    assert "/users/me/calendarList" in calls[0].url
    assert calls[1].meth == "POST"
    assert calls[1].url == insertEventUrl("work@example.com")
    assert calls[1].bearer == "access-1"
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled with an unlisted email-like calendar ID fails without an insert":
    let (home, db) = freshDb("waku-cal-gcal-choice-unlisted-id")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        return (200, """{"items": [
          {"id": "ana@example.com", "summary": "ana@example.com", "primary": true},
          {"id": "work@example.com", "summary": "Trabajo"}]}""")
      (599, "insert must not be called")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "ana@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix, calendarChoice = "other@example.com")
    assert "Google Calendar sync FAILED (" in msg
    assert "calendar 'other@example.com' not found; available calendars: " &
      "Primary, Trabajo" in msg
    assert "ana@example.com" notin msg
    assert "work@example.com" notin msg
    assert "waku connect google" notin msg
    assert "Saved to the local calendar only" notin msg
    assert "Also added to Google Calendar" notin msg
    assert calls.len == 1
    assert calls[0].meth == "GET"
    assert "/users/me/calendarList" in calls[0].url
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled with a unique substring calendar name fails without an insert":
    let (home, db) = freshDb("waku-cal-gcal-choice-substring")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        return (200, """{"items": [
          {"id": "ana@example.com", "summary": "ana@example.com", "primary": true},
          {"id": "work@example.com", "summary": "Trabajo"}]}""")
      (599, "insert must not be called")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "ana@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix, calendarChoice = "bajo")
    assert "Google Calendar sync FAILED (" in msg
    assert "calendar 'bajo' not found; available calendars: Primary, Trabajo" in msg
    assert "waku connect google" notin msg
    assert "Saved to the local calendar only" notin msg
    assert "Also added to Google Calendar" notin msg
    assert calls.len == 1
    assert calls[0].meth == "GET"
    assert "/users/me/calendarList" in calls[0].url
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled with an unknown calendar name fails without an insert":
    let (home, db) = freshDb("waku-cal-gcal-choice-missing")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        return (200, """{"items": [
          {"id": "ana@example.com", "summary": "ana@example.com", "primary": true},
          {"id": "work@example.com", "summary": "Trabajo"}]}""")
      (599, "insert must not be called")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "ana@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix, calendarChoice = "Ventas")
    assert "Google Calendar sync FAILED (" in msg
    assert "calendar 'Ventas' not found; available calendars: Primary, Trabajo" in msg
    assert "ana@example.com" notin msg
    assert "work@example.com" notin msg
    assert "Saved to the local calendar only" notin msg
    assert "Also added to Google Calendar" notin msg
    assert calls.len == 1
    assert calls[0].meth == "GET"
    assert "/users/me/calendarList" in calls[0].url
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled with a partial calendar list and absent choice is inconclusive and never inserts":
    let (home, db) = freshDb("waku-cal-gcal-choice-incomplete")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        if "pageToken" in url:
          return (500, """{"error": {"message": "page failed"}}""")
        return (200, """{"items": [
          {"id": "ana@example.com", "summary": "ana@example.com", "primary": true},
          {"id": "work@example.com", "summary": "Trabajo"}],
          "nextPageToken": "p2"}""")
      (599, "insert must not be called")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "ana@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix, calendarChoice = "Ventas")
    assert "Google Calendar sync FAILED (" in msg
    assert "could not be confirmed" in msg
    assert "incomplete" in msg
    assert "not found" notin msg
    assert "labels seen so far: Primary, Trabajo" in msg
    assert "ana@example.com" notin msg
    assert "work@example.com" notin msg
    assert "waku connect google" in msg
    assert "Saved to the local calendar only" notin msg
    assert "Also added to Google Calendar" notin msg
    assert calls.len == 2
    assert calls[0].meth == "GET"
    assert calls[1].meth == "GET"
    assert "pageToken=p2" in calls[1].url
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled tool takes the calendar argument and describes it":
    let (home, db) = freshDb("waku-cal-gcal-choice-tool")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        return (200, """{"items": [
          {"id": "pers@example.com", "summary": "pers@example.com", "primary": true},
          {"id": "work@example.com", "summary": "Trabajo"}]}""")
      (200, """{"id": "ev-1"}""")
    let tool = makeCreateEventTool(db, home, enabled = true,
      calendarId = "pers@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix)
    assert "Google Calendar" in tool.description
    assert "calendar" in tool.description
    assert "omit" in tool.description.toLowerAscii()
    assert "configured calendar" in tool.description
    assert tool.inputSchema["properties"].hasKey("calendar")
    let msg = tool.fn(%*{"title": "Dentist", "start": "2026-07-14T09:00",
      "calendar": "Trabajo"})
    assert "Also added to Google Calendar (calendar 'work@example.com'" in msg
    assert calls.len == 2
    assert calls[0].meth == "GET"
    assert calls[1].meth == "POST"
    assert calls[1].url == insertEventUrl("work@example.com")
    db.close()
    removeDir(home)

  test "enabled + 403 keeps the local event and gives reconnect guidance":
    let (home, db) = freshDb("waku-cal-gcal-403")
    googleToken(home)
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      (403, """{"error": {"message": "Request had insufficient authentication scopes."}}""")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "team@example.com", fetch = fetch,
      clock = proc(): int64 = nowUnix)
    assert msg.startsWith("Event created: 'Dentist' 2026-07-14T09:00 → " &
      "2026-07-14T10:00. Saved to the local calendar (" &
      home / "calendar.ics" & "). ")
    assert "Google Calendar sync FAILED (" in msg
    assert "HTTP 403" in msg
    assert "insufficient authentication scopes" in msg
    assert "waku connect google" in msg
    assert msg.endsWith("— the event is still in the local calendar.")
    assert "Saved to the local calendar only" notin msg
    assert "Also added to Google Calendar" notin msg
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled with no token reports FAILED and keeps the local event":
    let (home, db) = freshDb("waku-cal-gcal-notoken")
    var calls = 0
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      inc calls
      (200, """{"id": "ev-1"}""")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "primary", fetch = fetch,
      clock = proc(): int64 = nowUnix)
    assert "Google Calendar sync FAILED (" in msg
    assert "waku connect google" in msg
    assert "Saved to the local calendar only" notin msg
    assert "Also added to Google Calendar" notin msg
    assert calls == 0
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled with nil fetch fails honestly and keeps the local event":
    let (home, db) = freshDb("waku-cal-gcal-nofetch")
    googleToken(home)
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "primary", fetch = nil,
      clock = proc(): int64 = nowUnix)
    assert "Google Calendar sync FAILED (" in msg
    assert msg.endsWith("— the event is still in the local calendar.")
    assert "Saved to the local calendar only" notin msg
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    db.close()
    removeDir(home)

  test "enabled network failure reports HTTP 0 and keeps the local event":
    let (home, db) = freshDb("waku-cal-gcal-network")
    googleToken(home)
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      (0, "connection refused")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "primary", fetch = fetch,
      clock = proc(): int64 = nowUnix)
    assert "Google Calendar sync FAILED (" in msg
    assert "HTTP 0: connection refused" in msg
    assert "Saved to the local calendar only" notin msg
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    db.close()
    removeDir(home)

  test "enabled duplicate syncs existing row to current choice; disabled stays local":
    let (home, db) = freshDb("waku-cal-gcal-skip")
    googleToken(home)
    var calls: seq[tuple[url, meth, body, bearer: string]]
    var fail = false
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      calls.add((url, meth, body, bearer))
      if "/users/me/calendarList" in url:
        return (200, """{"items": [{"id": "work@example.com", "summary": "Trabajo"}]}""")
      if fail: return (403, """{"error": {"message": "denied"}}""")
      (200, """{"id": "ev-1"}""")
    discard db.createEvent(home, "Standup", "2026-07-14T09:00",
      "2026-07-14T11:30", "amy@example.com", "bring card")
    let off = db.createEvent(home, "Standup", "2026-07-14T09:00",
      enabled = false, fetch = fetch)
    assert off == "Event 'Standup' at 2026-07-14T09:00 already exists (not duplicated)."
    assert calls.len == 0
    let dup = db.createEvent(home, "Standup", "2026-07-14T09:00",
      "2026-07-14T12:00", "bob@example.com", "other", enabled = true,
      calendarId = "primary", fetch = fetch,
      clock = proc(): int64 = nowUnix, calendarChoice = "Trabajo")
    assert dup == "Event 'Standup' at 2026-07-14T09:00 already exists (not duplicated)." &
      " Saved to the local calendar (" & home / "calendar.ics" & "). Also added" &
      " to Google Calendar (calendar 'work@example.com'; attendee notifications" &
      " suppressed)."
    assert "Saved to the local calendar only" notin dup
    assert calls.len == 2 and calls[1].meth == "POST" and
      calls[1].url == insertEventUrl("work@example.com")
    let body = parseJson(calls[1].body)
    assert body["end"]["dateTime"].getStr() == "2026-07-14T11:30:00+02:00" and
      body["description"].getStr() == "bring card" and
      body["attendees"][0]["email"].getStr() == "amy@example.com"
    fail = true
    let failed = db.createEvent(home, "Standup", "2026-07-14T09:00",
      enabled = true, calendarId = "primary", fetch = fetch,
      clock = proc(): int64 = nowUnix)
    assert failed.startsWith("Event 'Standup' at 2026-07-14T09:00 already exists " &
      "(not duplicated). Saved to the local calendar (" & home / "calendar.ics" & "). ")
    assert "Google Calendar sync FAILED (HTTP 403: denied" in failed and
      "Saved to the local calendar only" notin failed
    let invalid = db.createEvent(home, "", "2026-07-14T09:00",
      enabled = true, calendarId = "primary", fetch = fetch,
      clock = proc(): int64 = nowUnix)
    assert invalid.startsWith("create_event needs at least a title and a start time")
    assert calls.len == 3
    db.close()
    removeDir(home)

  test "a failed local ICS write never calls Google":
    let (home, db) = freshDb("waku-cal-gcal-icsfail")
    googleToken(home)
    createDir(home / "calendar.ics")
    var calls = 0
    let fetch: GoogleHttpFn = proc(url, meth, body, bearer: string): tuple[
        status: int, text: string] {.closure.} =
      inc calls
      (200, """{"id": "ev-1"}""")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00",
      enabled = true, calendarId = "primary", fetch = fetch,
      clock = proc(): int64 = nowUnix)
    assert "could not be saved" in msg
    assert calls == 0
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "0"
    removeDir(home / "calendar.ics")
    db.close()
    removeDir(home)

  test "enabled tool description reflects sync instead of a capability draft":
    let (home, db) = freshDb("waku-cal-gcal-desc")
    let desc = makeCreateEventTool(db, home, enabled = true,
      calendarId = "team@example.com").description
    assert "Google Calendar" in desc
    assert "never writes" notin desc
    assert "capability_request" notin desc
    db.close()
    removeDir(home)

suite "INJEXT ICS text escaping":
  proc injectHome(name: string): string =
    result = getTempDir() / name
    if dirExists(result):
      removeDir(result)
    createDir(result)

  test "title and attendees cannot forge ICS lines and round-trip":
    let home = injectHome("waku-cal-ics-inject")
    let title = "Meet, Inc; Q3\\plan\nEND:VEVENT\nBEGIN:VEVENT\n" &
      "SUMMARY:forged"
    let attendees = "amy@example.com, bob\\bob; x\nX-Evil: 1"
    writeIcs(home, title, "2026-07-20T09:00", "2026-07-20T10:00",
      attendees)
    let lines = readFile(home / "calendar.ics").splitLines()
    assert lines.count("BEGIN:VEVENT") == 1, lines.join("|")
    assert lines.count("END:VEVENT") == 1, lines.join("|")
    assert "SUMMARY:Meet\\, Inc\\; Q3\\\\plan\\nEND:VEVENT\\n" &
      "BEGIN:VEVENT\\nSUMMARY:forged" in lines, lines.join("|")
    assert "DESCRIPTION:attendees: amy@example.com\\, " &
      "bob\\\\bob\\; x\\nX-Evil: 1" in lines, lines.join("|")
    let listed = icsLocalEvents(home)
    assert title in listed, listed
    assert attendees in listed, listed
    removeDir(home)

  test "a newline in a start time cannot split the DTSTART line":
    let home = injectHome("waku-cal-ics-inject-dt")
    writeIcs(home, "x", "2026-07-20T09:00\nEND:VEVENT",
      "2026-07-20T10:00", "")
    let lines = readFile(home / "calendar.ics").splitLines()
    assert lines.filterIt(it.len > 0).len == 10, lines.join("|")
    assert lines.count("END:VEVENT") == 1, lines.join("|")
    removeDir(home)

suite "S20 list_events from the home ICS (worker seam)":
  proc icsHome(name: string): string =
    result = getTempDir() / name
    if dirExists(result):
      removeDir(result)
    createDir(result)

  test "ICS rows window, order, limit and format like the db rows":
    let home = icsHome("waku-cal-ics")
    writeIcs(home, "New", "2026-07-20T09:00", "2026-07-20T10:00", "")
    writeIcs(home, "Mid", "2026-07-10T09:00", "2026-07-10T10:00", "bob")
    writeIcs(home, "Old", "2026-07-01T09:00", "2026-07-01T10:00", "")
    assert icsLocalEvents(home, "2026-07-10", "2026-07-10") ==
      "- Mid: 2026-07-10T09:00 → 2026-07-10T10:00 with bob"
    assert icsLocalEvents(home, "", "", 2).splitLines() == @[
      "- Old: 2026-07-01T09:00 → 2026-07-01T10:00",
      "- Mid: 2026-07-10T09:00 → 2026-07-10T10:00 with bob"]
    assert "Old" notin icsLocalEvents(home, "2026-07-10")
    # Finish-only window mirrors the db branch (start <= finish day).
    assert icsLocalEvents(home, "", "2026-07-10").splitLines() == @[
      "- Old: 2026-07-01T09:00 → 2026-07-01T10:00",
      "- Mid: 2026-07-10T09:00 → 2026-07-10T10:00 with bob"]
    # Limit 0 means the default 20: all three rows survive.
    assert icsLocalEvents(home, "", "", 0).splitLines().len == 3
    removeDir(home)

  test "a missing ICS answers the honest empty through the home tool":
    let home = icsHome("waku-cal-ics-empty")
    assert makeListEventsToolFromHome(home).fn(%*{}) ==
      "No events found. Checked: waku's local calendar."
    removeDir(home)

suite "OCR slice 6 dual-write consistency (CALDUAL)":
  test "a legacy DB with duplicate title+start opens, dedupes and backfills ICS":
    # Seeded old-schema DB (no UNIQUE) holding duplicates from the old
    # check-then-insert race. Opening must not crash; the store ends
    # consistent: one row (the earliest) and an ICS regenerated from it.
    let home = getTempDir() / "waku-cal-legacy-dup"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    block:
      let old = open(home / "state.db", "", "", "")
      old.exec(sql"""CREATE TABLE calendar_events (
          id INTEGER PRIMARY KEY, title TEXT NOT NULL, start TEXT NOT NULL,
          "end" TEXT, attendees TEXT DEFAULT '', notes TEXT DEFAULT '',
          created_at TEXT DEFAULT (datetime('now')))""")
      old.exec(sql"""INSERT INTO calendar_events (title, start, "end")
        VALUES ('Dentist', '2026-07-14T09:00', '2026-07-14T10:00')""")
      old.exec(sql"""INSERT INTO calendar_events (title, start, "end")
        VALUES ('Dentist', '2026-07-14T09:00', '2026-07-14T11:00')""")
      old.close()
    let db = connectDb(home)
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00")
    assert msg == "Event 'Dentist' at 2026-07-14T09:00 already exists " &
      "(not duplicated).", msg
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert db.getValue(sql"""SELECT "end" FROM calendar_events""") ==
      "2026-07-14T10:00", "the earliest row is the one kept"
    let ics = readFile(home / "calendar.ics")
    assert ics.splitLines().count("BEGIN:VEVENT") == 1, ics
    assert "SUMMARY:Dentist" in ics
    # Uniqueness is enforced now: a raw duplicate insert is refused.
    var refused = false
    try:
      db.exec(sql"""INSERT INTO calendar_events (title, start)
        VALUES ('Dentist', '2026-07-14T09:00')""")
    except CatchableError:
      refused = true
    assert refused, "UNIQUE(title, start) must refuse a raw duplicate"
    db.close()
    removeDir(home)

  test "a failed ICS write rolls the DB row back and a retry succeeds":
    # calendar.ics as a directory makes the publish fail AFTER the old
    # code had already committed the INSERT: the retry then hit
    # already-exists and the ICS never got the event (diverged stores).
    let (home, db) = freshDb("waku-cal-ics-fail")
    createDir(home / "calendar.ics")
    let msg = db.createEvent(home, "Dentist", "2026-07-14T09:00")
    assert "could not" in msg.toLowerAscii(), msg
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "0",
      "no row may survive a failed ICS publish"
    removeDir(home / "calendar.ics")
    discard db.createEvent(home, "Dentist", "2026-07-14T09:00")
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    assert "SUMMARY:Dentist" in readFile(home / "calendar.ics")
    db.close()
    removeDir(home)
