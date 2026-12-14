## OCR slice 6 CALDUAL pins that need the regeneration seam: the ICS is
## rebuilt from the DB (single source of truth) through the slice-3
## atomic-write helper, so a failed publish leaves the previous file
## byte-identical and the next regeneration converges from DB truth.
## Offline only: temp homes, a real temp state.db.

import std/os
import std/strutils
import std/unittest

import db_connector/db_sqlite

import ../src/calendar
import ../src/db

proc freshDb(name: string): tuple[home: string, db: DbConn] =
  let home = getTempDir() / name
  if dirExists(home):
    removeDir(home)
  result = (home, connectDb(home))

suite "OCR slice 6 calendar regeneration":
  test "regenerateIcs rebuilds the file from DB rows alone":
    let (home, db) = freshDb("waku-cal-regen")
    discard db.createEvent(home, "Dentist", "2026-07-14T09:00", "", "amy", "")
    discard db.createEvent(home, "Standup", "2026-07-15T08:00")
    removeFile(home / "calendar.ics")
    regenerateIcs(db, home)
    let ics = readFile(home / "calendar.ics")
    assert "SUMMARY:Dentist" in ics
    assert "SUMMARY:Standup" in ics
    assert icsLocalEvents(home).splitLines().len == 2
    db.close()
    removeDir(home)

  test "a failed publish leaves the previous ICS byte-identical, no temp":
    let (home, db) = freshDb("waku-cal-regen-fail")
    discard db.createEvent(home, "Dentist", "2026-07-14T09:00")
    let before = readFile(home / "calendar.ics")
    var raised = false
    try:
      regenerateIcs(db, home,
        beforeRename = proc() {.closure.} =
          raise newException(IOError, "publish died"))
    except CatchableError:
      raised = true
    assert raised
    assert readFile(home / "calendar.ics") == before
    for entry in walkDir(home):
      assert ".waku-tmp-" notin entry.path,
        "no staged temp may be left behind: " & entry.path
    db.close()
    removeDir(home)

  test "ensureCalendarUnique dedupes a legacy DB and enforces the key":
    let home = getTempDir() / "waku-caldual-ensure"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    block:
      let old = open(home / "state.db", "", "", "")
      old.exec(sql"""CREATE TABLE calendar_events (
          id INTEGER PRIMARY KEY, title TEXT NOT NULL, start TEXT NOT NULL,
          "end" TEXT, attendees TEXT DEFAULT '', notes TEXT DEFAULT '',
          created_at TEXT DEFAULT (datetime('now')))""")
      old.exec(sql"""INSERT INTO calendar_events (title, start)
        VALUES ('X', '2026-07-14T09:00'), ('X', '2026-07-14T09:00')""")
      old.close()
    let db = connectDb(home)  # opening a legacy DB must never crash boot
    ensureCalendarUnique(db)
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    ensureCalendarUnique(db)  # idempotent
    assert db.getValue(sql"SELECT COUNT(*) FROM calendar_events") == "1"
    db.close()
    removeDir(home)
