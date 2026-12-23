## Calendar tools — port of `waku/tools/calendar.py`'s local paths plus the
## Google read/write sides.
##
## `createEvent` writes SQLite + `calendar.ics`, then returns the exact
## local-only string when Google sync is off (the slice-1 marker the loop's
## partial-sync guard looks for). With `enabled=true` it inserts the event
## into Google Calendar through `syncToGoogleCalendar` after the local write
## succeeded: success appends Python's "Also added..." sentence, failure
## appends the FAILED sentence and leaves the local event untouched. Neither
## enabled string carries the local-only marker. The Apple sync branch stays
## out of scope.
##
## `list_events` is whole: `google_calendar.nim` reads every signed-in
## Google calendar, primary first, and this module composes the sections, so the reply names every
## source it actually consulted instead of calling an unread calendar empty.
##
## Known subset: the default `end` (start + 1h) is computed on the wall clock
## as naive local time. Python computes it tz-aware and then truncates to
## `[:16]`, so both agree on every naive input (the only kind the model and
## the evals produce); a tz-aware start across a DST transition could differ
## by the transition amount. Documented, not planned.

import std/algorithm
import std/json
import std/os
import std/strutils
import std/times

import db_connector/db_sqlite

import ./atomicwrite
import ./google_auth
import ./google_calendar
import ./tools

const
  localCalendarOnlyMarker* = "Saved to the local calendar only"
    ## The marker the loop's partial-sync guard looks for; every local-only
    ## create_event result must carry it verbatim.

proc compactDt*(s: string): string =
  ## `2026-07-14T09:00` -> `20260714T090000`. Port of `_write_ics.dt`.
  ## CR/LF are dropped too: a line break here would split the DTSTART /
  ## DTEND property and could forge further ICS lines (INJEXT).
  result = s.replace("-", "").replace(":", "")
    .replace("\r", "").replace("\n", "")
  if s.len == 16:
    result.add("00")

proc icsEscapeText(s: string): string =
  ## RFC 5545 TEXT escaping: backslash first, then `;` and `,`, then a
  ## line break as the literal two characters `\n`. A value carrying
  ## CR/LF, `BEGIN:VEVENT` or a forged trailer stays inside its own
  ## property line (INJEXT). Benign text without those characters is
  ## returned byte-identical.
  result = s.replace("\\", "\\\\").replace(";", "\\;")
    .replace(",", "\\,").replace("\r\n", "\\n")
    .replace("\r", "\\n").replace("\n", "\\n")

proc icsUnescapeText*(s: string): string =
  ## The parser's half of `icsEscapeText`: `\n`/`\N` back to a line
  ## break, `\\`, `\,` and `\;` to the literal character. An unknown
  ## escape (a pre-fix file's literal backslash) is kept verbatim.
  ## Exported for the other ICS reader (`triage.todaysEvents`), so every
  ## reader unescapes what `writeIcs` escapes (INJEXT).
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      case s[i + 1]
      of 'n', 'N': result.add '\n'
      of ',', ';', '\\': result.add s[i + 1]
      else:
        result.add s[i]
        result.add s[i + 1]
      i += 2
    else:
      result.add s[i]
      inc i

proc icsEventText(title, start, finish, attendees: string): string =
  ## One VEVENT block, escaped (INJEXT). Notes are NOT in the ICS,
  ## same as Python.
  "BEGIN:VEVENT\n" &
    "SUMMARY:" & icsEscapeText(title) & "\n" &
    "DTSTART:" & compactDt(start) & "\n" &
    "DTEND:" & compactDt(finish) & "\n" &
    "DESCRIPTION:attendees: " & icsEscapeText(attendees) & "\n" &
    "END:VEVENT\n"

proc writeIcs*(home, title, start, finish, attendees: string) =
  ## Append a minimal VEVENT, keeping the file a valid VCALENDAR.
  ## Port of `_write_ics`. OCR slice 6 (CALDUAL): published through
  ## the slice-3 atomic-write seam (temp+rename) instead of an
  ## in-place truncate-rewrite a crash could tear. `createEvent`
  ## itself no longer appends — it regenerates from the DB below.
  let icsPath = home / "calendar.ics"
  var body: string
  if fileExists(icsPath):
    body = readFile(icsPath).replace("END:VCALENDAR\n", "")
  else:
    body = "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//waku-agent//EN\n"
  atomicWriteFile(icsPath,
    body & icsEventText(title, start, finish, attendees) & "END:VCALENDAR\n")

proc regenerateIcs*(db: DbConn, home: string,
    beforeRename: proc() {.closure.} = nil) =
  ## Rebuild `calendar.ics` wholesale from the DB rows — the DB is the
  ## single source of truth (OCR slice 6, CALDUAL), so a publish that
  ## died midway cannot diverge: the next regeneration converges from
  ## the rows. Published via the slice-3 atomic seam; `beforeRename`
  ## is its injectable failure point for tests. Raises `IOError` on a
  ## failed publish, leaving the previous file byte-identical.
  var body = "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//waku-agent//EN\n"
  for row in db.getAllRows(sql("""SELECT title, start, "end", attendees
    FROM calendar_events ORDER BY start, id""")):
    body.add(icsEventText(row[0], row[1], row[2], row[3]))
  body.add("END:VCALENDAR\n")
  atomicWriteFile(home / "calendar.ics", body, beforeRename)

proc ensureCalendarUnique*(db: DbConn) =
  ## Enforce UNIQUE(title, start) — the natural key `createEvent`'s
  ## idempotence check already assumes — without ever refusing to
  ## open a legacy DB (OCR slice 6, CALDUAL). A DB seeded before the
  ## index existed may hold duplicates from the old check-then-insert
  ## race: keep the earliest row per key, drop the later copies, then
  ## create the index. Idempotent; a failure that survives dedupe
  ## fails soft (no index) rather than crashing the caller — the
  ## SELECT check in `createEvent` still dedupes at the tool seam.
  try:
    db.exec(sql"""CREATE UNIQUE INDEX IF NOT EXISTS
      calendar_events_title_start_uq
      ON calendar_events(title, start)""")
    return
  except CatchableError:
    discard
  try:
    db.exec(sql"""DELETE FROM calendar_events WHERE id NOT IN
      (SELECT MIN(id) FROM calendar_events GROUP BY title, start)""")
  except CatchableError:
    return
  try:
    db.exec(sql"""CREATE UNIQUE INDEX IF NOT EXISTS
      calendar_events_title_start_uq
      ON calendar_events(title, start)""")
  except CatchableError:
    discard

proc defaultEnd*(start: string): string =
  ## Start + 1h formatted back to minute precision. Port of the `end`
  ## default in `create_event`.
  format(parse(start[0 ..< min(16, start.len)], "yyyy-MM-dd'T'HH:mm") +
    initDuration(hours = 1), "yyyy-MM-dd'T'HH:mm")

proc createEvent*(db: DbConn, home, title, start: string, finish = "",
                  attendees = "", notes = "",
                  enabled = false, calendarId = "primary",
                  fetch: GoogleHttpFn = nil,
                  clock: GoogleClockFn = nil,
                  calendarChoice = ""): string =
  ## Port of `create_event`: title/start guard, `[:16]` normalization,
  ## title+start idempotence, SQLite + ICS write. The default `enabled=false`
  ## keeps the exact slice-1 local-only string with its marker; when enabled,
  ## the Google insert runs only after both local writes succeeded and a sync
  ## failure never rolls the local event back. `calendarChoice` is the user's
  ## per-request destination words and is ignored while sync is disabled.
  if title.len == 0 or start.len == 0:
    return "create_event needs at least a title and a start time " &
      "(ISO 8601, e.g. 2026-07-14T09:00). Please call it again with both."
  var endTime = if finish.len == 0: defaultEnd(start) else: finish
  let startNorm = start[0 ..< min(16, start.len)]
  endTime = endTime[0 ..< min(16, endTime.len)]
  # OCR slice 6 (CALDUAL): the not-duplicated promise is backed by a
  # UNIQUE(title, start) index, not only the check below — two racing
  # creators can both pass the SELECT, but only one INSERT lands.
  ensureCalendarUnique(db)
  let existing = db.getValue(sql"SELECT id FROM calendar_events WHERE title = ? AND start = ?",
                             title, startNorm)
  if existing.len > 0:
    # Repair path: an earlier create may have died between the INSERT
    # and the ICS publish. Regenerating from DB truth on this retry
    # backfills the ICS instead of reporting exists forever.
    try:
      regenerateIcs(db, home)
    except CatchableError:
      discard  # DB truth stands; the next retry regenerates again
    if not enabled:
      return "Event '" & title & "' at " & startNorm & " already exists (not duplicated)."
    let row = db.getAllRows(sql"""SELECT title, start, "end", attendees, notes
      FROM calendar_events WHERE id = ?""", existing)[0]
    let sync = syncToGoogleCalendar(fetch, home, row[0], row[1], row[2],
      row[3], row[4],
      (if calendarId.strip().len == 0: "primary" else: calendarId),
      (if clock == nil: getTime().toUnix else: clock()), calendarChoice)
    return "Event '" & title & "' at " & startNorm &
      " already exists (not duplicated). Saved to the local calendar (" &
      home / "calendar.ics" & "). " & sync
  try:
    db.exec(sql"""INSERT INTO calendar_events (title, start, "end", attendees, notes)
                  VALUES (?,?,?,?,?)""",
            title, startNorm, endTime, attendees, notes)
  except CatchableError:
    # Lost an insert race (or the index refused a duplicate the SELECT
    # just missed): if the row is there now, this is the already-
    # exists answer, with the ICS regenerated from DB truth.
    if db.getValue(sql"SELECT id FROM calendar_events WHERE title = ? AND start = ?",
                   title, startNorm).len > 0:
      try:
        regenerateIcs(db, home)
      except CatchableError:
        discard
      return "Event '" & title & "' at " & startNorm &
        " already exists (not duplicated)."
    raise
  let insertedId = db.getValue(sql"SELECT last_insert_rowid()")
  try:
    regenerateIcs(db, home)
  except CatchableError as exc:
    # The DB row must not survive a failed ICS publish: roll it back
    # so a retry can create the event whole instead of hitting
    # already-exists with the ICS missing it forever. If the rollback
    # itself fails, the exists-path regeneration above still repairs
    # DB-to-ICS divergence on the next call.
    try:
      discard db.execAffectedRows(sql"DELETE FROM calendar_events WHERE id = ?",
                                  insertedId)
    except CatchableError:
      discard
    return "Event '" & title & "' at " & startNorm &
      " could not be saved: writing calendar.ics failed (" & exc.msg &
      "). Nothing was saved — please try again."
  let icsPath = home / "calendar.ics"
  let base = "Event created: '" & title & "' " & startNorm & " → " & endTime &
    (if attendees.len > 0: " with " & attendees else: "") & ". "
  if not enabled:
    let where = localCalendarOnlyMarker & " (" & icsPath & ")." &
      " Not synced to Google Calendar or any other calendar app; import the ICS " &
      "manually: open " & icsPath & "."
    return base & where
  let targetCalendar = if calendarId.strip().len == 0: "primary"
                      else: calendarId
  let nowUnix = if clock == nil: getTime().toUnix else: clock()
  let sync = syncToGoogleCalendar(fetch, home, title, startNorm, endTime,
    attendees, notes, targetCalendar, nowUnix, calendarChoice)
  return base & "Saved to the local calendar (" & icsPath & "). " & sync

proc localEvents*(db: DbConn, start = "", finish = "", limit = 20): string =
  ## Port of `local_events`: date-windowed rows oldest-first by start,
  ## `""` when nothing matches (the caller frames the empty case).
  ## Four branch queries instead of one dynamic string: `db_sqlite` binds
  ## varargs, not a param sequence, so the filter combination is explicit.
  let effective = $(max(1, min(if limit == 0: 20 else: limit, 100)))
  let base = """SELECT title, start, "end", attendees FROM calendar_events"""
  var rows: seq[Row]
  if start.len > 0 and finish.len > 0:
    rows = db.getAllRows(sql(base & " WHERE start >= ? AND start <= ? ORDER BY start LIMIT ?"),
      start[0 ..< min(10, start.len)], finish[0 ..< min(10, finish.len)] & "T23:59", effective)
  elif start.len > 0:
    rows = db.getAllRows(sql(base & " WHERE start >= ? ORDER BY start LIMIT ?"),
      start[0 ..< min(10, start.len)], effective)
  elif finish.len > 0:
    rows = db.getAllRows(sql(base & " WHERE start <= ? ORDER BY start LIMIT ?"),
      finish[0 ..< min(10, finish.len)] & "T23:59", effective)
  else:
    rows = db.getAllRows(sql(base & " ORDER BY start LIMIT ?"), effective)
  if rows.len == 0:
    return ""
  var lines: seq[string] = @[]
  for r in rows:
    lines.add("- " & r[0] & ": " & r[1] & " → " & r[2] &
      (if r[3].len > 0: " with " & r[3] else: ""))
  return lines.join("\n")

proc expandedDt(compact: string): string =
  ## `20260714T090000` -> `2026-07-14T09:00`, the db row's display
  ## shape (seconds dropped, as the `[:16]` normalization stores).
  if compact.len >= 15 and compact[8] == 'T':
    result = compact[0 .. 3] & "-" & compact[4 .. 5] & "-" &
      compact[6 .. 7] & "T" & compact[9 .. 10] & ":" & compact[11 .. 12]
  else:
    result = compact

proc icsLocalEvents*(home: string, start = "", finish = "",
    limit = 20): string =
  ## S20: the DbConn-free local half — `home/calendar.ics` parsed
  ## with exactly `localEvents`' window, order, limit and framing.
  ## The ICS is the complete local-created set (only `createEvent`
  ## writes it, append-only; no update/delete-event tools exist).
  ## A missing file is an empty local calendar, never an error.
  let path = home / "calendar.ics"
  if not fileExists(path):
    return ""
  type IcsEvent = tuple[title, start, finish, attendees: string]
  var events: seq[IcsEvent] = @[]
  var cur: IcsEvent
  var inEvent = false
  for line in readFile(path).splitLines():
    if line == "BEGIN:VEVENT":
      inEvent = true
      cur = ("", "", "", "")
    elif line == "END:VEVENT" and inEvent:
      events.add(cur)
      inEvent = false
    elif inEvent:
      if line.startsWith("SUMMARY:"):
        cur.title = icsUnescapeText(line[8 .. ^1])
      elif line.startsWith("DTSTART:"):
        cur.start = expandedDt(line[8 .. ^1])
      elif line.startsWith("DTEND:"):
        cur.finish = expandedDt(line[6 .. ^1])
      elif line.startsWith("DESCRIPTION:"):
        var rest = line[12 .. ^1]
        if rest.startsWith("attendees:"):
          rest = rest[10 .. ^1]
        cur.attendees = icsUnescapeText(rest.strip(leading = true))
  let lo = if start.len > 0: start[0 ..< min(10, start.len)] else: ""
  let hi = if finish.len > 0:
             finish[0 ..< min(10, finish.len)] & "T23:59"
           else:
             ""
  var kept: seq[IcsEvent] = @[]
  for ev in events:
    if lo.len > 0 and ev.start < lo:
      continue
    if hi.len > 0 and ev.start > hi:
      continue
    kept.add(ev)
  kept.sort(proc(a, b: IcsEvent): int = cmp(a.start, b.start))
  let effective = max(1, min(if limit == 0: 20 else: limit, 100))
  var lines: seq[string] = @[]
  for ev in kept:
    if lines.len >= effective:
      break
    lines.add("- " & ev.title & ": " & ev.start & " → " & ev.finish &
      (if ev.attendees.len > 0: " with " & ev.attendees else: ""))
  lines.join("\n")

proc listEventsComposedFromLocal*(local, home: string,
    googleFetch: GoogleHttpFn, nowUnix: int64, start = "", finish = "",
    limit = 20): string =
  ## The composition half of `list_events`, local source already
  ## framed by the caller (db rows in the loop, ICS rows in the
  ## worker — S20): every connected source, labelled, plus the
  ## sentence naming which ones were consulted.
  var sections: seq[string] = @[]
  var checked: seq[string] = @[]

  if home.len > 0 and isGoogleConnected(home):
    checked.add("Google Calendar")
    let google = googleCalendarSection(googleFetch, home, nowUnix, start,
      finish, limit)
    if google.len > 0:
      sections.add("From Google Calendar:\n" & google)

  checked.add("waku's local calendar")
  if local.len > 0:
    sections.add("From waku's local calendar (events waku created):\n" & local)

  if sections.len > 0:
    return sections.join("\n\n")
  let window = if start.len > 0 or finish.len > 0:
    " between " & start & " and " & finish
  else: ""
  return "No events found" & window & ". Checked: " & checked.join(", ") & "."

proc listEventsComposed*(db: DbConn, home: string, googleFetch: GoogleHttpFn,
    nowUnix: int64, start = "", finish = "", limit = 20): string =
  ## Port of `list_events`: every connected source, labelled, plus the sentence
  ## naming which ones were consulted. The Google section contributes real rows
  ## or an explicit failure; only an empty Google day is folded into the
  ## "No events found. Checked: ..." summary.
  listEventsComposedFromLocal(localEvents(db, start, finish, limit), home,
    googleFetch, nowUnix, start, finish, limit)

proc listEventsLocal*(db: DbConn, start = "", finish = "",
                      limit = 20): string =
  ## The local-only half: the exact string `list_events` answers when nobody
  ## signed in for Google. One implementation, so a change to the framing
  ## cannot drift between the two callers.
  listEventsComposed(db, "", nil, 0, start, finish, limit)

proc makeCreateEventTool*(db: DbConn, home: string,
    enabled = false, calendarId = "primary",
    fetch: GoogleHttpFn = nil, clock: GoogleClockFn = nil): Tool =
  ## Registry wiring for `create_event`: local-only by default, Google sync
  ## when the caller passes the settings gate, calendar id, fetch and clock.
  let targetCalendar = if calendarId.strip().len == 0: "primary"
                      else: calendarId
  let description = if enabled:
    "Create a calendar event in Waku's local calendar and sync it to Google " &
      "Calendar (configured calendar '" & targetCalendar & "'). Use whenever " &
      "the user wants to schedule, book, or plan something at a specific time. " &
      "If the user names a calendar, pass their words in `calendar` (a " &
      "calendar name, \"primary\", or a raw calendar ID); omit it to use the " &
      "configured calendar. The reply says whether Google Calendar sync " &
      "succeeded or FAILED; relay it exactly and never claim sync unless the " &
      "result says it was added."
  else:
    "Create a calendar event in Waku's local calendar only " &
      "(SQLite + calendar.ics). It never writes to Google Calendar or Apple " &
      "Calendar. Use whenever the user wants to schedule, book, or plan " &
      "something at a specific time. If the user asks to sync the event to " &
      "Google Calendar, this tool cannot do it: after saving locally, call " &
      "capability_request with action \"draft\" exactly once before answering."
  Tool(name: "create_event",
    description: description,
    inputSchema: %*{"type": "object",
      "properties": {
        "title": {"type": "string", "description": "Short event title"},
        "start": {"type": "string", "description": "Start time, ISO 8601, e.g. 2026-07-14T09:00"},
        "end": {"type": "string", "description": "End time, ISO 8601. Defaults to start + 1h."},
        "attendees": {"type": "string", "description": "Comma-separated names/emails"},
        "notes": {"type": "string", "description": "Optional context for the event"},
        "calendar": {"type": "string", "description": "Optional Google Calendar destination: calendar name, \"primary\", or ID. Omit to use the configured calendar."}},
      "required": ["title", "start"]},
    fn: proc(args: JsonNode): string =
      createEvent(db, home, strArg(args, "title"), strArg(args, "start"),
                  strArg(args, "end"), strArg(args, "attendees"),
                  strArg(args, "notes"), enabled, targetCalendar, fetch, clock,
                  strArg(args, "calendar")))

type
  LocalEventsFn* = proc(start, finish: string, limit: int): string {.closure.}
    ## One framed local-calendar read (the loop's db rows or the
    ## worker's ICS rows, S20) — the seam between the two tools.

proc makeListEventsToolWith*(local: LocalEventsFn, home = "",
    googleFetch: GoogleHttpFn = liveGoogleFetch,
    clock: GoogleClockFn = nil): Tool =
  ## Shared `list_events` wiring (S20): one factory, the local
  ## source decides the seam. `home`
  ## decides whether Google is even a candidate (its token file); `googleFetch`
  ## is the injected socket, nil in the default build tests, and `clock` pins
  ## "today" so a test never races midnight.
  Tool(name: "list_events",
    description: "Read the user's calendar across every connected source " &
      "(Google Calendar when signed in, plus waku's own local calendar). " &
      "Use whenever the user asks what's on their calendar / schedule for a day, " &
      "week, yesterday, etc. Dates are ISO (e.g. 2026-07-10); omit both to list " &
      "everything upcoming. For 'yesterday'/'today' resolve the date from the " &
      "current time given in your system prompt. The result labels which " &
      "calendar each event came from — repeat that when it matters.",
    inputSchema: %*{"type": "object",
      "properties": {
        "start": {"type": "string", "description": "earliest date to include, ISO (e.g. 2026-07-10)"},
        "end": {"type": "string", "description": "latest date to include, ISO (e.g. 2026-07-10)"},
        "limit": {"type": "integer", "description": "max events to return (default 20)"}},
      "required": []},
    fn: proc(args: JsonNode): string =
      let nowUnix = if clock == nil: getTime().toUnix else: clock()
      let winStart = strArg(args, "start")
      let winEnd = strArg(args, "end")
      let lim = intArg(args, "limit", 20)
      listEventsComposedFromLocal(local(winStart, winEnd, lim), home,
        googleFetch, nowUnix, winStart, winEnd, lim))

proc makeListEventsTool*(db: DbConn, home = "",
    googleFetch: GoogleHttpFn = liveGoogleFetch,
    clock: GoogleClockFn = nil): Tool =
  ## The loop's tool: local rows from the parent DbConn.
  makeListEventsToolWith(
    proc(start, finish: string, limit: int): string {.closure.} =
      localEvents(db, start, finish, limit),
    home, googleFetch, clock)

proc makeListEventsToolFromHome*(home: string,
    googleFetch: GoogleHttpFn = liveGoogleFetch,
    clock: GoogleClockFn = nil): Tool =
  ## S20: the worker's tool — the same factory over the home ICS,
  ## holding no DbConn, so a subprocess worker can bind it.
  makeListEventsToolWith(
    proc(start, finish: string, limit: int): string {.closure.} =
      icsLocalEvents(home, start, finish, limit),
    home, googleFetch, clock)
