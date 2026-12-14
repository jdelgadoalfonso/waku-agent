## Calendar tools — port of `waku/tools/calendar.py`'s local paths plus the
## Google READ side.
##
## `createEvent` writes SQLite + `calendar.ics` and returns the exact local-only
## strings. The Apple sync branch and the Google WRITE branch
## (`sync_to_google_calendar`) are OUT of scope and land with the gateway
## phases: the local-only create output IS the exact Python output when both
## sync flags are off, so parity holds for the ported scope.
##
## `list_events` is whole: `google_calendar.nim` reads the signed-in primary
## calendar and this module composes the sections, so the reply names every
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

import ./google_auth
import ./google_calendar
import ./tools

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

proc writeIcs*(home, title, start, finish, attendees: string) =
  ## Append a minimal VEVENT, keeping the file a valid VCALENDAR.
  ## Port of `_write_ics` (notes are NOT in the ICS, same as Python).
  let icsPath = home / "calendar.ics"
  let event = "BEGIN:VEVENT\n" &
    "SUMMARY:" & icsEscapeText(title) & "\n" &
    "DTSTART:" & compactDt(start) & "\n" &
    "DTEND:" & compactDt(finish) & "\n" &
    "DESCRIPTION:attendees: " & icsEscapeText(attendees) & "\n" &
    "END:VEVENT\n"
  var body: string
  if fileExists(icsPath):
    body = readFile(icsPath).replace("END:VCALENDAR\n", "")
  else:
    body = "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//waku-agent//EN\n"
  writeFile(icsPath, body & event & "END:VCALENDAR\n")

proc defaultEnd*(start: string): string =
  ## Start + 1h formatted back to minute precision. Port of the `end`
  ## default in `create_event`.
  format(parse(start[0 ..< min(16, start.len)], "yyyy-MM-dd'T'HH:mm") +
    initDuration(hours = 1), "yyyy-MM-dd'T'HH:mm")

proc createEvent*(db: DbConn, home, title, start: string, finish = "",
                  attendees = "", notes = ""): string =
  ## Port of `create_event` with both sync flags off: title/start guard,
  ## `[:16]` normalization, title+start idempotence, SQLite + ICS write,
  ## and the exact local-only return strings.
  if title.len == 0 or start.len == 0:
    return "create_event needs at least a title and a start time " &
      "(ISO 8601, e.g. 2026-07-14T09:00). Please call it again with both."
  var endTime = if finish.len == 0: defaultEnd(start) else: finish
  let startNorm = start[0 ..< min(16, start.len)]
  endTime = endTime[0 ..< min(16, endTime.len)]
  let existing = db.getValue(sql"SELECT id FROM calendar_events WHERE title = ? AND start = ?",
                             title, startNorm)
  if existing.len > 0:
    return "Event '" & title & "' at " & startNorm & " already exists (not duplicated)."
  db.exec(sql"""INSERT INTO calendar_events (title, start, "end", attendees, notes)
                VALUES (?,?,?,?,?)""",
          title, startNorm, endTime, attendees, notes)
  writeIcs(home, title, startNorm, endTime, attendees)
  let icsPath = home / "calendar.ics"
  let where = "Saved to the local calendar (" & icsPath & ")." &
    " Not synced to any calendar app (enable with WAKU_APPLE_CALENDAR=1 " &
    "or WAKU_GOOGLE_CALENDAR=1, or import manually: open " & icsPath & ")."
  return "Event created: '" & title & "' " & startNorm & " → " & endTime &
    (if attendees.len > 0: " with " & attendees else: "") & ". " & where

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
  ## naming which ones were consulted. The Google section contributes only real
  ## rows, so "No events found. Checked: ..." stays a true statement about
  ## calendars that were actually read.
  listEventsComposedFromLocal(localEvents(db, start, finish, limit), home,
    googleFetch, nowUnix, start, finish, limit)

proc listEventsLocal*(db: DbConn, start = "", finish = "",
                      limit = 20): string =
  ## The local-only half: the exact string `list_events` answers when nobody
  ## signed in for Google. One implementation, so a change to the framing
  ## cannot drift between the two callers.
  listEventsComposed(db, "", nil, 0, start, finish, limit)

proc makeCreateEventTool*(db: DbConn, home: string): Tool =
  ## Registry wiring for `create_event` (local-only scope).
  Tool(name: "create_event",
    description: "Create a calendar event on the user's local calendar. Use whenever the user " &
      "wants to schedule, book, or plan something at a specific time.",
    inputSchema: %*{"type": "object",
      "properties": {
        "title": {"type": "string", "description": "Short event title"},
        "start": {"type": "string", "description": "Start time, ISO 8601, e.g. 2026-07-14T09:00"},
        "end": {"type": "string", "description": "End time, ISO 8601. Defaults to start + 1h."},
        "attendees": {"type": "string", "description": "Comma-separated names/emails"},
        "notes": {"type": "string", "description": "Optional context for the event"}},
      "required": ["title", "start"]},
    fn: proc(args: JsonNode): string =
      createEvent(db, home, strArg(args, "title"), strArg(args, "start"),
                  strArg(args, "end"), strArg(args, "attendees"), strArg(args, "notes")))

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
