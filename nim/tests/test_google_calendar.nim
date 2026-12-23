## `list_events` over Google Calendar: the URL, the window, the lines and the
## sentence for every failure. Offline only: the one HTTP seam is a recorder,
## so no socket exists.
##
## The rule these pin is the one the port got wrong: a calendar that was never
## read must never be reported as an empty one.

import std/json
import std/os
import std/strutils
import std/times
import std/unicode
import std/unittest

import db_connector/db_sqlite

import ../src/calendar
import ../src/db
import ../src/google_auth
import ../src/google_calendar

type
  Answer = proc(url: string): tuple[status: int, text: string] {.closure.}
  Recorder = ref object
    calls: seq[tuple[url, meth, body, bearer: string]]
    answer: Answer

proc newRecorder(answer: Answer): Recorder =
  Recorder(calls: @[], answer: answer)

proc fetchOf(rec: Recorder): GoogleHttpFn =
  result = proc(url, meth, body, bearer: string): tuple[status: int,
      text: string] {.closure.} =
    rec.calls.add((url, meth, body, bearer))
    rec.answer(url)

proc freshHome(name: string): tuple[home: string, db: DbConn] =
  let home = getTempDir() / name
  if dirExists(home):
    removeDir(home)
  createDir(home)
  result = (home, connectDb(home))

proc tokenFile(home: string, unixExpiry: int64) =
  ## The calendar's OWN file, in the shape `connect.nim` writes: an integer
  ## epoch. Never `gmail-token.json` — revoking mail must not break this.
  let record = %*{"token": "access-1", "refresh_token": "refresh-1",
    "token_uri": "https://oauth2.googleapis.com/token",
    "client_id": "cid", "client_secret": "secret",
    "scopes": ["https://www.googleapis.com/auth/calendar.events.readonly"],
    "expiry": unixExpiry}
  writeFile(home / "google-token.json", $record)

proc emptyAnswer(url: string): tuple[status: int, text: string] =
  (200, """{"items": []}""")

proc itemsBody(entries: seq[JsonNode]): string =
  $ %*{"items": entries}

proc withPrimaryCalendarList(events: Answer): Answer =
  ## Route a one-calendar account: `calendarList` answers the primary
  ## entry, every other URL goes to the events answer the test scripted.
  result = proc(url: string): tuple[status: int, text: string] {.closure.} =
    if "/users/me/calendarList" in url:
      return (200, itemsBody(@[%*{"id": "ana@example.com",
        "summary": "ana@example.com", "primary": true}]))
    events(url)

proc sampleCalendarList(url: string): tuple[status: int, text: string] =
  ## One primary plus two named calendars, enough to exercise every match
  ## tier of per-request calendar resolution.
  (200, itemsBody(@[
    %*{"id": "ana@example.com", "summary": "ana@example.com",
      "primary": true},
    %*{"id": "work@example.com", "summary": "Trabajo"},
    %*{"id": "team-calendar", "summary": "Equipo"}]))

# 2026-10-28T10:38:12Z, the instant the port's own connect wrote in the
# Gmail tests. Madrid is +01:00 then, so the local day is 2026-10-28 too.
const nowUnix = 1793183892'i64

suite "google calendar: the window and the URL":

  test "an empty start/end means the user's today, local midnight to midnight":
    let bounds = windowBounds("", "", nowUnix)
    assert bounds.s == "2026-10-28"
    assert bounds.e == "2026-10-28"
    assert bounds.lo == "2026-10-28T00:00:00+01:00"
    assert bounds.hi == "2026-10-29T00:00:00+01:00"

  test "a timestamp is cut to its day, and end defaults to start":
    let bounds = windowBounds("2026-07-10T09:00:00", "", nowUnix)
    assert bounds.s == "2026-07-10"
    assert bounds.e == "2026-07-10"
    assert bounds.hi == "2026-07-11T00:00:00+01:00"

  test "the request expands recurrences and orders by start":
    ## Without `singleEvents=true` a weekly meeting is one row and "what do I
    ## have today?" misses it — the exact question this tool answers.
    let url = eventsUrl("2026-10-28T00:00:00+01:00", "2026-10-29T00:00:00+01:00", 20)
    assert url.startsWith("https://www.googleapis.com/calendar/v3/calendars/primary/events?")
    assert "timeMin=2026-10-28T00%3A00%3A00%2B01%3A00" in url
    assert "timeMax=2026-10-29T00%3A00%3A00%2B01%3A00" in url
    assert "singleEvents=true" in url
    assert "orderBy=startTime" in url
    assert url.endsWith("maxResults=20")

  test "a non-primary calendar ID is percent-encoded in the events path":
    let url = eventsUrl("2026-10-28T00:00:00+01:00", "2026-10-29T00:00:00+01:00",
      20, "team@example.com")
    assert "/calendars/team%40example.com/events?" in url

  test "calendarList asks for a full page and carries the page token encoded":
    assert calendarListUrl() ==
      "https://www.googleapis.com/calendar/v3/users/me/calendarList?maxResults=250"
    # `encodeUrl` writes a query space as `+`, which decodes back to one.
    assert calendarListUrl("next page").endsWith("&pageToken=next+page")

suite "google calendar: write sync inserts (slice 2)":

  test "the insert URL names the encoded calendar and suppresses updates":
    assert insertEventUrl() == googleCalendarApiBase &
      "/calendars/primary/events?sendUpdates=none"
    assert insertEventUrl("team@example.com") == googleCalendarApiBase &
      "/calendars/team%40example.com/events?sendUpdates=none"

  test "the event body maps normalized local times with the local offset":
    let body = googleEventBody("Dentist", "2026-07-14T09:00",
      "2026-07-14T10:00", "Alice <alice@example.com>, bob@example.com, Carol",
      "bring card", nowUnix)
    assert body["summary"].getStr() == "Dentist"
    assert body["start"]["dateTime"].getStr() == "2026-07-14T09:00:00+02:00"
    assert body["end"]["dateTime"].getStr() == "2026-07-14T10:00:00+02:00"
    assert body["description"].getStr() == "bring card"
    assert body["attendees"].len == 2
    assert body["attendees"][0]["email"].getStr() == "alice@example.com"
    assert body["attendees"][1]["email"].getStr() == "bob@example.com"

  test "the event offset follows the event date, not the clock":
    let julyBody = googleEventBody("Dentist", "2026-07-14T09:00",
      "2026-07-14T10:00", "", "", nowUnix)
    assert julyBody["start"]["dateTime"].getStr() ==
      "2026-07-14T09:00:00+02:00"
    let januaryBody = googleEventBody("Dentist", "2026-01-14T09:00",
      "2026-01-14T10:00", "", "", nowUnix)
    assert januaryBody["start"]["dateTime"].getStr() ==
      "2026-01-14T09:00:00+01:00"
    assert januaryBody["end"]["dateTime"].getStr() ==
      "2026-01-14T10:00:00+01:00"
    let januaryClock = parse("2026-01-14T12:00:00",
      "yyyy-MM-dd'T'HH:mm:ss", utc()).toTime.toUnix
    let julyFromJanuaryClock = googleEventBody("Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", januaryClock)
    assert julyFromJanuaryClock["start"]["dateTime"].getStr() ==
      "2026-07-14T09:00:00+02:00"
    let julyClock = parse("2026-07-14T12:00:00",
      "yyyy-MM-dd'T'HH:mm:ss", utc()).toTime.toUnix
    let januaryFromJulyClock = googleEventBody("Dentist",
      "2026-01-14T09:00", "2026-01-14T10:00", "", "", julyClock)
    assert januaryFromJulyClock["start"]["dateTime"].getStr() ==
      "2026-01-14T09:00:00+01:00"

  test "empty notes and attendees without an address are omitted":
    let body = googleEventBody("Dentist", "2026-07-14T09:00",
      "2026-07-14T10:00", "Alice, Bob <not-an-email>, ,", "", nowUnix)
    assert not body.hasKey("description")
    assert not body.hasKey("attendees")

  test "a successful insert posts the body with the token bearer":
    let (home, db) = freshHome("waku-gcal-insert-ok")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (200, """{"id": "ev-1"}"""))
    let msg = syncToGoogleCalendar(rec.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "ana@example.com", "notes",
      "team@example.com", nowUnix)
    assert msg == "Also added to Google Calendar (calendar 'team@example.com'; " &
      "attendee notifications suppressed)."
    assert rec.calls.len == 1
    assert rec.calls[0].meth == "POST"
    assert rec.calls[0].url == insertEventUrl("team@example.com")
    assert rec.calls[0].bearer == "access-1"
    let sent = parseJson(rec.calls[0].body)
    assert sent["summary"].getStr() == "Dentist"
    assert sent["attendees"][0]["email"].getStr() == "ana@example.com"
    db.close()
    removeDir(home)

  test "no token fails honestly and guides reconnecting":
    let (home, db) = freshHome("waku-gcal-insert-notoken")
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (599, "must not be called"))
    let msg = syncToGoogleCalendar(rec.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix)
    assert msg.startsWith("Google Calendar sync FAILED (")
    assert "waku connect google" in msg
    assert msg.endsWith("— the event is still in the local calendar.")
    assert rec.calls.len == 0
    db.close()
    removeDir(home)

  test "403 failure carries Google's reason and the reconnect guidance":
    let (home, db) = freshHome("waku-gcal-insert-403")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (403, """{"error": {"message": "Request had insufficient authentication scopes."}}"""))
    let msg = syncToGoogleCalendar(rec.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix)
    assert msg.startsWith("Google Calendar sync FAILED (")
    assert "HTTP 403" in msg
    assert "insufficient authentication scopes" in msg
    assert "waku connect google" in msg
    assert msg.endsWith("— the event is still in the local calendar.")
    assert rec.calls.len == 1
    db.close()
    removeDir(home)

  test "long failure detail is cut to 160 chars like Python":
    let (home, db) = freshHome("waku-gcal-insert-long")
    tokenFile(home, nowUnix + 3600)
    let long = "x".repeat(300)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (500, long))
    let msg = syncToGoogleCalendar(rec.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix)
    let open = msg.find('(')
    let close = msg.find(')')
    assert open >= 0 and close > open
    let detail = msg[open + 1 ..< close]
    assert detail.len == 160, $detail.len
    assert detail.startsWith("HTTP 500: ")
    db.close()
    removeDir(home)

  test "long non-ASCII failure detail is cut on a UTF-8 boundary":
    let (home, db) = freshHome("waku-gcal-insert-utf8")
    tokenFile(home, nowUnix + 3600)
    let long = "a" & "é".repeat(200)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (500, long))
    let msg = syncToGoogleCalendar(rec.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix)
    let open = msg.find('(')
    let close = msg.find(')')
    assert open >= 0 and close > open
    let detail = msg[open + 1 ..< close]
    assert detail.len <= 160, $detail.len
    assert validateUtf8(detail) == -1,
      "invalid UTF-8 at byte " & $validateUtf8(detail)
    assert detail.startsWith("HTTP 500: ")
    db.close()
    removeDir(home)

  test "nil transport failure carries reconnect guidance":
    let (home, db) = freshHome("waku-gcal-insert-nilfetch")
    tokenFile(home, nowUnix + 3600)
    let msg = syncToGoogleCalendar(nil, home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix)
    assert msg.startsWith("Google Calendar sync FAILED (")
    assert "HTTP transport is not configured" in msg
    assert "waku connect google" in msg
    assert msg.endsWith("— the event is still in the local calendar.")
    db.close()
    removeDir(home)

  test "network and transport-exception failures carry reconnect guidance":
    let (home, db) = freshHome("waku-gcal-insert-network")
    tokenFile(home, nowUnix + 3600)
    let recZero = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (0, "connection refused"))
    let zeroMsg = syncToGoogleCalendar(recZero.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix)
    assert zeroMsg.startsWith("Google Calendar sync FAILED (")
    assert "HTTP 0: connection refused" in zeroMsg
    assert "waku connect google" in zeroMsg
    let recExc = newRecorder(proc(url: string): tuple[status: int, text: string] =
      raise newException(IOError, "socket down"))
    let excMsg = syncToGoogleCalendar(recExc.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix)
    assert excMsg.startsWith("Google Calendar sync FAILED (")
    assert "HTTP 0: socket down" in excMsg
    assert "waku connect google" in excMsg
    db.close()
    removeDir(home)

  test "calendar list transport failure during resolution carries reconnect guidance":
    let (home, db) = freshHome("waku-gcal-resolve-transport")
    tokenFile(home, nowUnix + 3600)
    let recHttp = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (500, """{"error": {"message": "boom"}}"""))
    let httpMsg = syncToGoogleCalendar(recHttp.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix,
      "Trabajo")
    assert httpMsg.startsWith("Google Calendar sync FAILED (")
    assert "HTTP 500: boom" in httpMsg
    assert "waku connect google" in httpMsg
    assert recHttp.calls.len == 1
    assert recHttp.calls[0].meth == "GET"
    let recExc = newRecorder(proc(url: string): tuple[status: int, text: string] =
      raise newException(IOError, "socket down"))
    let excMsg = syncToGoogleCalendar(recExc.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix,
      "Trabajo")
    assert excMsg.startsWith("Google Calendar sync FAILED (")
    assert "socket down" in excMsg
    assert "waku connect google" in excMsg
    assert recExc.calls.len == 1
    db.close()
    removeDir(home)

  test "a definitive not-found calendar does not carry reconnect guidance":
    let (home, db) = freshHome("waku-gcal-resolve-missing")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(sampleCalendarList)
    let msg = syncToGoogleCalendar(rec.fetchOf(), home, "Dentist",
      "2026-07-14T09:00", "2026-07-14T10:00", "", "", "primary", nowUnix,
      "Ventas")
    assert msg.startsWith("Google Calendar sync FAILED (")
    assert "not found; available calendars: Primary, Trabajo, Equipo" in msg
    assert "waku connect google" notin msg
    assert rec.calls.len == 1
    db.close()
    removeDir(home)

suite "google calendar: per-request calendar resolution":

  test "empty or blank choice uses the configured calendar, blank falls back to primary":
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (599, "must not be called"))
    let configured = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "",
      "team@example.com")
    assert configured.id == "team@example.com"
    assert configured.detail == ""
    let blank = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "   ",
      "  ")
    assert blank.id == "primary"
    assert blank.detail == ""
    assert rec.calls.len == 0

  test "primary aliases resolve without listing calendars":
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (599, "must not be called"))
    for alias in ["primary", "PRIMARY", "principal", " Principal "]:
      let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", alias,
        "team@example.com")
      assert got.id == "primary", alias
      assert got.detail == "", alias
    assert rec.calls.len == 0

  test "a raw ID containing @ resolves only by exact listed ID match":
    let rec = newRecorder(sampleCalendarList)
    let listed = resolveGoogleCalendarId(rec.fetchOf(), "access-1",
      "WORK@EXAMPLE.COM", "configured@example.com")
    assert listed.id == "work@example.com"
    assert listed.detail == ""
    assert rec.calls.len == 1
    assert "/users/me/calendarList" in rec.calls[0].url

  test "an unlisted raw ID containing @ is not used directly":
    let rec = newRecorder(sampleCalendarList)
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1",
      "other@example.com", "configured@example.com")
    assert got.id == ""
    assert got.detail == "calendar 'other@example.com' not found; available " &
      "calendars: Primary, Trabajo, Equipo"
    assert "ana@example.com" notin got.detail
    assert "work@example.com" notin got.detail
    assert rec.calls.len == 1
    assert "/users/me/calendarList" in rec.calls[0].url

  test "exact label match is case-insensitive and returns the calendar ID":
    let rec = newRecorder(sampleCalendarList)
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "trabajo",
      "configured@example.com")
    assert got.id == "work@example.com"
    assert got.detail == ""
    assert rec.calls.len == 1
    assert "/users/me/calendarList" in rec.calls[0].url
    assert rec.calls[0].bearer == "access-1"

  test "exact ID match is case-insensitive":
    let rec = newRecorder(sampleCalendarList)
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1",
      "TEAM-CALENDAR", "configured@example.com")
    assert got.id == "team-calendar"
    assert got.detail == ""
    assert rec.calls.len == 1

  test "a unique substring of label or ID no longer resolves":
    let rec = newRecorder(sampleCalendarList)
    let byLabel = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "bajo",
      "configured@example.com")
    assert byLabel.id == ""
    assert byLabel.detail == "calendar 'bajo' not found; available calendars: " &
      "Primary, Trabajo, Equipo"
    let byId = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "team-cal",
      "configured@example.com")
    assert byId.id == ""
    assert byId.detail == "calendar 'team-cal' not found; available calendars: " &
      "Primary, Trabajo, Equipo"
    assert rec.calls.len == 2

  test "not found lists available labels, never raw IDs":
    let rec = newRecorder(sampleCalendarList)
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "Ventas",
      "configured@example.com")
    assert got.id == ""
    assert got.detail == "calendar 'Ventas' not found; available calendars: " &
      "Primary, Trabajo, Equipo"
    assert "ana@example.com" notin got.detail
    assert "work@example.com" notin got.detail
    assert rec.calls.len == 1

  test "a substring is never a match and lists labels":
    let rec = newRecorder(sampleCalendarList)
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "a",
      "configured@example.com")
    assert got.id == ""
    assert got.detail == "calendar 'a' not found; available calendars: " &
      "Primary, Trabajo, Equipo"
    assert rec.calls.len == 1

  test "calendar list failure surfaces the failure and resolves nothing":
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (500, """{"error": {"message": "boom"}}"""))
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "Trabajo",
      "configured@example.com")
    assert got.id == ""
    assert "could not be confirmed" in got.detail
    assert "incomplete" in got.detail
    assert "labels seen so far: none" in got.detail
    assert "HTTP 500: boom" in got.detail
    assert rec.calls.len == 1

  test "a transport exception while listing surfaces as unavailable":
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      raise newException(IOError, "socket down"))
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "Trabajo",
      "configured@example.com")
    assert got.id == ""
    assert got.detail.startsWith(googleCalendarUnavailablePrefix)
    assert "socket down" in got.detail
    assert rec.calls.len == 1

  test "partial list label match is inconclusive, unique exact ID resolves":
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      if "pageToken" in url:
        return (500, """{"error": {"message": "page failed"}}""")
      (200, $ %*{"items": @[%*{"id": "work@example.com",
        "summary": "Trabajo"}], "nextPageToken": "p2"}))
    let byLabel = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "trabajo",
      "configured@example.com")
    assert byLabel.id == "" and "could not be confirmed" in byLabel.detail
    assert "incomplete" in byLabel.detail and
      "labels seen so far: Trabajo" in byLabel.detail
    let byId = resolveGoogleCalendarId(rec.fetchOf(), "access-1",
      "WORK@EXAMPLE.COM", "configured@example.com")
    assert byId.id == "work@example.com" and byId.detail == ""
    assert rec.calls.len == 4

  test "ambiguous label or ID matches refuse to resolve and list labels only":
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (200, """{"items": [
        {"id": "a@example.com", "summary": "Trabajo"},
        {"id": "b@example.com", "summary": "Trabajo"},
        {"id": "x@example.com", "summary": "Ventas"},
        {"id": "ventas", "summary": "Otro"},
        {"id": "dup@example.com", "summary": "Uno"},
        {"id": "dup@example.com", "summary": "Dos"},
        {"id": "real-id", "summary": "alias@example.com"}]}"""))
    for (choice, hints) in [("Trabajo", "Trabajo"), ("Ventas", "Ventas, Otro"),
        ("DUP@EXAMPLE.COM", "Uno, Dos")]:
      let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", choice,
        "configured@example.com")
      assert got.id == "" and "calendar '" & choice &
        "' matches multiple calendars" in got.detail
      assert hints in got.detail
    let byLabelOnly = resolveGoogleCalendarId(rec.fetchOf(), "access-1",
      "alias@example.com", "configured@example.com")
    assert byLabelOnly.id == "" and "not found" in byLabelOnly.detail
    assert "real-id" notin byLabelOnly.detail
    assert rec.calls.len == 4

  test "a unique substring against a partial list is inconclusive":
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      if "pageToken" in url:
        return (500, """{"error": {"message": "page failed"}}""")
      (200, $ %*{"items": @[%*{"id": "work@example.com",
        "summary": "Trabajo"}], "nextPageToken": "p2"}))
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "bajo",
      "configured@example.com")
    assert got.id == ""
    assert "could not be confirmed" in got.detail
    assert "incomplete" in got.detail
    assert "not found" notin got.detail
    assert "labels seen so far: Trabajo" in got.detail
    assert rec.calls.len == 2

  test "partial list with no match is inconclusive, not a definitive not-found":
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      if "pageToken" in url:
        return (500, """{"error": {"message": "page failed"}}""")
      (200, $ %*{"items": @[
        %*{"id": "ana@example.com", "summary": "ana@example.com",
          "primary": true},
        %*{"id": "work@example.com", "summary": "Trabajo"}],
        "nextPageToken": "p2"}))
    let got = resolveGoogleCalendarId(rec.fetchOf(), "access-1", "Ventas",
      "configured@example.com")
    assert got.id == ""
    assert "could not be confirmed" in got.detail
    assert "incomplete" in got.detail
    assert "not found" notin got.detail
    assert "labels seen so far: Primary, Trabajo" in got.detail
    assert "ana@example.com" notin got.detail
    assert "work@example.com" notin got.detail
    assert "HTTP 500: page failed" in got.detail
    assert rec.calls.len == 2

suite "google calendar: the token refresh it shares with Gmail":

  test "the token endpoint is the one call that is not JSON":
    ## Sending `client_id=...&grant_type=refresh_token` as `application/json`
    ## is refused with "Invalid JSON payload received. Unexpected token.
    ## client_id=...". That is how EVERY refresh in this port failed, so a
    ## signed-in user with an expired access token was told to sign in again
    ## while a good refresh_token sat on disk — the calendar read and Gmail
    ## both. The live fetch picks the encoding from this rule.
    assert wantsFormBody("https://oauth2.googleapis.com/token")
    assert wantsFormBody("https://token.example.invalid/token")
    assert not wantsFormBody("https://www.googleapis.com/calendar/v3/calendars/primary/events")
    assert not wantsFormBody("https://gmail.googleapis.com/gmail/v1/users/me/messages")

  test "a refresh body is the form the endpoint wants, never JSON":
    let token = %*{"client_id": "cid", "client_secret": "sec",
      "refresh_token": "ref", "expiry": 1}
    let body = refreshBody(token)
    assert body == "client_id=cid&client_secret=sec&refresh_token=ref&" &
      "grant_type=refresh_token"
    assert not body.startsWith("{")


suite "google calendar: the lines the model reads":

  test "title | start | attendees, in that order":
    let line = eventLine(%*{"summary": "Reunión Tutores",
      "start": {"dateTime": "2026-10-29T20:00:00+01:00"},
      "attendees": @[%*{"email": "ana@example.com"},
        %*{"email": "bob@example.com"}]})
    assert line == "Reunión Tutores | 2026-10-29T20:00:00+01:00 | ana@example.com, bob@example.com"

  test "an all-day event has no dateTime and is still an answer":
    ## Gmail's sibling case: the field the line reads changes shape, and a
    ## blank "when" would make the model guess.
    let line = eventLine(%*{"summary": "Vacaciones", "start": {"date": "2026-10-29"}})
    assert line == "Vacaciones | 2026-10-29"

  test "an event with no title says so instead of printing nothing":
    assert eventLine(%*{"start": {"date": "2026-10-29"}}) == "(no title) | 2026-10-29"

  test "an attendee without an email is skipped, not rendered empty":
    let line = eventLine(%*{"summary": "X", "start": {"date": "2026-10-29"},
      "attendees": @[%*{"displayName": "Ana"}, %*{"email": "bob@example.com"}]})
    assert line == "X | 2026-10-29 | bob@example.com"

suite "google calendar: what each failure reads as":

  test "no token at all is the sign-in sentence, and spends no call":
    let (home, db) = freshHome("waku-gcal-notoken")
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (599, "must not be called"))
    let text = listGoogleEvents(rec.fetchOf(), home, nowUnix)
    assert text == googleCalendarHint
    assert "/connect google" in text
    assert rec.calls.len == 0
    db.close()
    removeDir(home)

  test "a signed-in calendar with nothing in it says which window was read":
    let (home, db) = freshHome("waku-gcal-empty")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(withPrimaryCalendarList(emptyAnswer))
    assert listGoogleEvents(rec.fetchOf(), home, nowUnix, "2026-10-28",
      "2026-10-28") == "No Google Calendar events between 2026-10-28 and 2026-10-28."
    assert rec.calls.len == 2
    assert "/users/me/calendarList" in rec.calls[0].url
    assert rec.calls[1].bearer == "access-1"
    assert rec.calls[1].meth == "GET"
    assert "/calendars/ana@example.com/events" in
      rec.calls[1].url.replace("%40", "@")
    db.close()
    removeDir(home)

  test "a disabled API keeps Google's own instruction":
    let (home, db) = freshHome("waku-gcal-apioff")
    tokenFile(home, nowUnix + 3600)
    const body = """{"error": {"code": 403, "message": "Google Calendar API has not been used in project 771409951767 before or it is disabled. Enable it by visiting https://console.developers.google.com/apis/api/calendar-json.googleapis.com/overview?project=771409951767 then retry."}}"""
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (403, body))
    let text = listGoogleEvents(rec.fetchOf(), home, nowUnix)
    assert text.startsWith(googleCalendarUnavailablePrefix)
    assert "https://console.developers.google.com/apis/api/calendar-json.googleapis.com/overview?project=771409951767" in text
    db.close()
    removeDir(home)

  test "an expired token is refreshed from the calendar's own file":
    ## The shared loader, one file per capability: the refresh must write
    ## `google-token.json` and never touch Gmail's.
    let (home, db) = freshHome("waku-gcal-refresh")
    tokenFile(home, nowUnix - 10)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      if "oauth2" in url:
        return (200, """{"access_token": "access-2", "expires_in": 3600}""")
      if "/users/me/calendarList" in url:
        return (200, itemsBody(@[%*{"id": "ana@example.com",
          "summary": "ana@example.com", "primary": true}]))
      (200, """{"items": []}"""))
    discard listGoogleEvents(rec.fetchOf(), home, nowUnix)
    assert "oauth2.googleapis.com/token" in rec.calls[0].url.replace("%2F", "/").replace("%3A", ":")
    assert rec.calls.len == 3
    assert "/users/me/calendarList" in rec.calls[1].url
    assert rec.calls[1].bearer == "access-2"
    assert rec.calls[2].bearer == "access-2"
    let saved = parseJson(readFile(home / "google-token.json"))
    assert saved["token"].getStr() == "access-2"
    assert saved["expiry"].kind == JInt
    assert not fileExists(home / "gmail-token.json")
    db.close()
    removeDir(home)

  test "a token_uri off the https allowlist is refused before any request (OAUTH)":
    # OAUTH (OCR slice 3): the refresh endpoint came verbatim from the
    # on-disk token file, so a tampered file redirected client_secret +
    # refresh_token to an attacker host (or plain http). Refused before
    # any fetch is spent: treat as not connected.
    for badUri in ["http://oauth2.googleapis.com/token",
        "https://evil.example/token",
        "https://oauth2.googleapis.com.evil.example/token",
        "https://user@oauth2.googleapis.com/token",
        "https://oauth2.googleapis.com:8443/token",
        "https://oauth2.googleapis.com/token?x=1",
        "https://oauth2.googleapis.com/not-token"]:
      let (home, db) = freshHome("waku-gcal-badendpoint")
      writeFile(home / "google-token.json", $ %*{"token": "access-1",
        "refresh_token": "refresh-1", "token_uri": badUri,
        "client_id": "cid", "client_secret": "secret",
        "expiry": nowUnix - 10})
      let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
        (599, "must not be called"))
      let text = listGoogleEvents(rec.fetchOf(), home, nowUnix)
      assert text == googleCalendarHint, badUri & " -> " & text
      assert rec.calls.len == 0, "a request was spent on " & badUri
      db.close()
      removeDir(home)

  test "the allowlisted Google token endpoints are accepted":
    assert googleTokenEndpointOk("https://oauth2.googleapis.com/token")
    assert googleTokenEndpointOk("https://accounts.google.com/o/oauth2/token")
    assert not googleTokenEndpointOk("")
    assert not googleTokenEndpointOk("oauth2.googleapis.com/token")
    assert googleAuthEndpointOk("https://accounts.google.com/o/oauth2/auth")
    assert not googleAuthEndpointOk("https://accounts.google.com/o/oauth2/token")
    assert not googleAuthEndpointOk("http://accounts.google.com/o/oauth2/auth")

  test "an expired token with no refresh_token is not connected, and spends no call":
    let (home, db) = freshHome("waku-gcal-norefresh")
    writeFile(home / "google-token.json", $ %*{"token": "access-1",
      "expiry": nowUnix - 10})
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (599, "must not be called"))
    assert listGoogleEvents(rec.fetchOf(), home, nowUnix) == googleCalendarHint
    assert rec.calls.len == 0
    db.close()
    removeDir(home)

suite "list_events: every connected source, labelled":

  test "Google and local rows arrive in their own sections":
    let (home, db) = freshHome("waku-gcal-both")
    tokenFile(home, nowUnix + 3600)
    discard db.createEvent(home, "Dentist", "2026-10-28T09:00")
    let rec = newRecorder(withPrimaryCalendarList(
      proc(url: string): tuple[status: int, text: string] =
        (200, itemsBody(@[%*{"summary": "Reunión",
          "start": {"dateTime": "2026-10-28T20:00:00+01:00"}}]))))
    let text = listEventsComposed(db, home, rec.fetchOf(), nowUnix, "2026-10-28",
      "2026-10-28")
    assert text == "From Google Calendar:\n" &
      "Reunión | 2026-10-28T20:00:00+01:00\n\n" &
      "From waku's local calendar (events waku created):\n" &
      "- Dentist: 2026-10-28T09:00 → 2026-10-28T10:00"
    db.close()
    removeDir(home)

  test "the home (ICS) variant composes the same labelled sections (S20)":
    let (home, db) = freshHome("waku-gcal-home")
    tokenFile(home, nowUnix + 3600)
    writeIcs(home, "Dentist", "2026-10-28T09:00", "2026-10-28T10:00", "")
    let rec = newRecorder(withPrimaryCalendarList(
      proc(url: string): tuple[status: int, text: string] =
        (200, itemsBody(@[%*{"summary": "Reunión",
          "start": {"dateTime": "2026-10-28T20:00:00+01:00"}}]))))
    let text = makeListEventsToolFromHome(home, rec.fetchOf(),
      proc(): int64 = nowUnix).fn(%*{"start": "2026-10-28",
        "end": "2026-10-28"})
    assert text == "From Google Calendar:\n" &
      "Reunión | 2026-10-28T20:00:00+01:00\n\n" &
      "From waku's local calendar (events waku created):\n" &
      "- Dentist: 2026-10-28T09:00 → 2026-10-28T10:00"
    db.close()
    removeDir(home)

  test "an empty Google day is not a section, but the checked line names it":
    ## The bug this whole module exists for: the reply has to say whether
    ## Google was read, so "no events" is never mistaken for "not looked at".
    let (home, db) = freshHome("waku-gcal-checked")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(withPrimaryCalendarList(emptyAnswer))
    let text = listEventsComposed(db, home, rec.fetchOf(), nowUnix, "2026-10-28",
      "2026-10-28")
    assert text == "No events found between 2026-10-28 and 2026-10-28." &
      " Checked: Google Calendar, waku's local calendar."
    assert rec.calls.len == 2
    assert "/users/me/calendarList" in rec.calls[0].url
    db.close()
    removeDir(home)

  test "without a token Google is not consulted and not claimed":
    let (home, db) = freshHome("waku-gcal-nosignin")
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (599, "must not be called"))
    let text = listEventsComposed(db, home, rec.fetchOf(), nowUnix)
    assert text == "No events found. Checked: waku's local calendar."
    assert rec.calls.len == 0
    db.close()
    removeDir(home)

  test "a Google failure is reported beside the local rows, never hidden":
    let (home, db) = freshHome("waku-gcal-fail")
    tokenFile(home, nowUnix + 3600)
    discard db.createEvent(home, "Dentist", "2026-10-28T09:00")
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      (401, """{"error": {"message": "Invalid Credentials"}}"""))
    let text = listEventsComposed(db, home, rec.fetchOf(), nowUnix,
      "2026-10-28", "2026-10-28")
    assert text == "From Google Calendar:\n" &
      "Google Calendar unavailable (HTTP 401: Invalid Credentials)\n\n" &
      "From waku's local calendar (events waku created):\n" &
      "- Dentist: 2026-10-28T09:00 → 2026-10-28T10:00"
    # Two spent calls: the calendar list (refused) and the primary-alias
    # fallback (refused the same way) — one unavailable line, not two.
    assert rec.calls.len == 2
    assert "/users/me/calendarList" in rec.calls[0].url
    assert "/calendars/primary/events" in rec.calls[1].url
    db.close()
    removeDir(home)

  test "every Google calendar is read, primary first and labelled":
    let (home, db) = freshHome("waku-gcal-all-calendars")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      if "/users/me/calendarList" in url:
        return (200, itemsBody(@[
          %*{"id": "work@example.com", "summary": "Work"},
          %*{"id": "ana@example.com", "summary": "ana@example.com",
            "primary": true}]))
      if "work" in url:
        return (200, itemsBody(@[%*{"summary": "Sprint review",
          "start": {"dateTime": "2026-10-28T18:00:00+01:00"}}]))
      (200, itemsBody(@[%*{"summary": "Reunión",
        "start": {"dateTime": "2026-10-28T20:00:00+01:00"}}])))
    let text = listEventsComposed(db, home, rec.fetchOf(), nowUnix,
      "2026-10-28", "2026-10-28")
    assert text == "From Google Calendar:\n" &
      "[Primary]\n" &
      "Reunión | 2026-10-28T20:00:00+01:00\n\n" &
      "[Work]\n" &
      "Sprint review | 2026-10-28T18:00:00+01:00"
    assert rec.calls.len == 3
    assert "/users/me/calendarList" in rec.calls[0].url
    assert "/calendars/ana@example.com/events" in
      rec.calls[1].url.replace("%40", "@")
    assert "/calendars/work@example.com/events" in
      rec.calls[2].url.replace("%40", "@")
    db.close()
    removeDir(home)

  test "calendarList pagination is followed before any events are read":
    let (home, db) = freshHome("waku-gcal-paged")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      if "pageToken=next+page" in url:
        return (200, itemsBody(@[%*{"id": "work@example.com",
          "summary": "Work"}]))
      if "/users/me/calendarList" in url:
        return (200, $ %*{"items": @[%*{"id": "ana@example.com",
          "summary": "ana@example.com", "primary": true}],
          "nextPageToken": "next page"})
      if "work" in url:
        return (200, itemsBody(@[%*{"summary": "Sprint review",
          "start": {"dateTime": "2026-10-28T18:00:00+01:00"}}]))
      (200, itemsBody(@[%*{"summary": "Reunión",
        "start": {"dateTime": "2026-10-28T20:00:00+01:00"}}])))
    let text = listEventsComposed(db, home, rec.fetchOf(), nowUnix,
      "2026-10-28", "2026-10-28")
    assert text == "From Google Calendar:\n" &
      "[Primary]\n" &
      "Reunión | 2026-10-28T20:00:00+01:00\n\n" &
      "[Work]\n" &
      "Sprint review | 2026-10-28T18:00:00+01:00"
    assert rec.calls.len == 4
    assert "/users/me/calendarList?maxResults=250" in rec.calls[0].url
    assert "pageToken=next+page" in rec.calls[1].url
    db.close()
    removeDir(home)

  test "one calendar failing does not hide the calendars that answered":
    let (home, db) = freshHome("waku-gcal-partial")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      if "/users/me/calendarList" in url:
        return (200, itemsBody(@[
          %*{"id": "work@example.com", "summary": "Work"},
          %*{"id": "ana@example.com", "summary": "ana@example.com",
            "primary": true}]))
      if "work" in url:
        return (403, """{"error": {"message": "No access to this calendar"}}""")
      (200, itemsBody(@[%*{"summary": "Reunión",
        "start": {"dateTime": "2026-10-28T20:00:00+01:00"}}])))
    let text = listEventsComposed(db, home, rec.fetchOf(), nowUnix,
      "2026-10-28", "2026-10-28")
    assert text == "From Google Calendar:\n" &
      "[Primary]\n" &
      "Reunión | 2026-10-28T20:00:00+01:00\n\n" &
      "[Work] Google Calendar unavailable (HTTP 403: No access to this calendar)"
    assert rec.calls.len == 3
    db.close()
    removeDir(home)

  test "a refused calendar list still reads primary, failure kept visible":
    ## A token minted before the metadata scope existed cannot list
    ## calendars. The known `primary` alias still reads, and the refusal
    ## rides above its events instead of silently narrowing the account
    ## to one calendar.
    let (home, db) = freshHome("waku-gcal-fallback")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(proc(url: string): tuple[status: int, text: string] =
      if "/users/me/calendarList" in url:
        return (403, """{"error": {"message": "Insufficient Permission"}}""")
      (200, itemsBody(@[%*{"summary": "Reunión",
        "start": {"dateTime": "2026-10-28T20:00:00+01:00"}}])))
    let text = listEventsComposed(db, home, rec.fetchOf(), nowUnix,
      "2026-10-28", "2026-10-28")
    assert text == "From Google Calendar:\n" &
      "Google Calendar unavailable (HTTP 403: Insufficient Permission)\n\n" &
      "Reunión | 2026-10-28T20:00:00+01:00"
    assert rec.calls.len == 2
    assert "/calendars/primary/events" in rec.calls[1].url
    db.close()
    removeDir(home)

suite "list_events: the tool wiring":

  test "home decides whether Google is a candidate, and the clock is injected":
    let (home, db) = freshHome("waku-gcal-tool")
    tokenFile(home, nowUnix + 3600)
    let rec = newRecorder(withPrimaryCalendarList(
      proc(url: string): tuple[status: int, text: string] =
        (200, itemsBody(@[%*{"summary": "Reunión",
          "start": {"dateTime": "2026-10-28T20:00:00+01:00"}}]))))
    let tool = makeListEventsTool(db, home, rec.fetchOf(),
      proc(): int64 = nowUnix)
    let text = tool.fn(%*{"start": "2026-10-28", "end": "2026-10-28"})
    assert text.startsWith("From Google Calendar:\nReunión")
    assert "/users/me/calendarList" in rec.calls[0].url
    assert "timeMin=2026-10-28T00%3A00%3A00%2B01%3A00" in rec.calls[1].url
    db.close()
    removeDir(home)

  test "with no home the tool is exactly the local one it used to be":
    let (home, db) = freshHome("waku-gcal-tool-local")
    discard db.createEvent(home, "Dentist", "2026-10-28T09:00")
    let tool = makeListEventsTool(db)
    assert tool.fn(%*{}) == "From waku's local calendar (events waku created):\n" &
      "- Dentist: 2026-10-28T09:00 → 2026-10-28T10:00"
    db.close()
    removeDir(home)
