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
