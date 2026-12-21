## Google Calendar — read the user's real schedule.
##
## The port shipped `list_events` reading only its sqlite (`calendar.nim`),
## which was honest in the reply but not in the product: the Connections row
## promised Google Calendar and the tool answered "no events" for a calendar it
## never looked at. This module is the read half Python has had all along
## (`waku/tools/google_calendar.py` plus `list_google_events` in
## `waku/tools/calendar.py`).
##
## Read-only, like Python's default: `calendar.events.readonly`. Creating and
## syncing events (Python's `sync_to_google_calendar`) is a WRITE path behind
## its own switch and is deliberately not here — the blast radius of a stolen
## token stays "someone can see your day", not "someone can move your life".
##
## Its own token file (`google-token.json`), never Gmail's, so revoking one
## leaves the other working. Sign-in stays where Python put it: one `connect`
## consent writes both files (see `connect.nim`) and asks for the metadata
## scope CalendarList needs to enumerate every calendar.
##
## Nothing here raises on the model's behalf; every failure is a sentence.

import std/json
import std/os
import std/strutils
import std/times
import std/uri

import ./google_auth
import ./wire

const
  googleCalendarApiBase* = "https://www.googleapis.com/calendar/v3"
  googleCalendarReadScope* =
    "https://www.googleapis.com/auth/calendar.events.readonly"
    ## The events scope this read path needs, and the one the sign-in asks
    ## for. Documented here rather than passed around: the token file already
    ## records which scopes it was granted, exactly like Python's reader.
  googleCalendarListScope* =
    "https://www.googleapis.com/auth/calendar.readonly"
    ## The metadata scope `calendarList.list` needs to enumerate the user's
    ## calendars. The events scope alone can read a known calendar (such as
    ## the `primary` alias) but cannot discover the others.
  googleCalendarId* = "primary"
    ## Google's alias for the user's primary calendar. The all-calendars
    ## read resolves the actual calendar IDs from `calendarList` and uses
    ## this alias only as the fallback when listing itself is unavailable;
    ## `WAKU_GOOGLE_CALENDAR_ID` remains a create/sync setting, not used
    ## here.
  googleCalendarHint* = "Google Calendar is not connected yet." &
    " Type `/connect google` in the dashboard chat, or run" &
    " `waku connect google` in a terminal — either opens your browser to" &
    " sign in."
  googleCalendarUnavailablePrefix* = "Google Calendar unavailable"
  noGoogleEventsPrefix* = "No Google Calendar events"

proc googleCalendarTokenPath*(home: string): string =
  ## The calendar's own file — never `gmail-token.json`. Revoking mail must
  ## not break the calendar, and signing out of one must not silently break
  ## the other.
  home / "google-token.json"

proc isGoogleConnected*(home: string): bool =
  ## True when a token file exists. Cheap and side-effect free: callers use it
  ## to decide whether to even mention Google, so it must never open a socket.
  ## Port of Python's `is_connected`.
  fileExists(googleCalendarTokenPath(home))

proc googleCalendarAccessToken*(fetch: GoogleHttpFn, home: string,
    nowUnix: int64): string =
  ## The bearer for one read, or "" when the user never signed in.
  accessToken(fetch, googleCalendarTokenPath(home), nowUnix)

proc trimDay*(s: string): string =
  ## `(start or today)[:10]`: a bare date, even when the model passes a full
  ## timestamp.
  s[0 ..< min(10, s.len)]

proc nextDay*(day: string): string =
  ## The exclusive upper bound Python builds with `timedelta(days=1)`.
  format(parse(day, "yyyy-MM-dd") + initDuration(days = 1), "yyyy-MM-dd")

proc windowBounds*(start, finish: string, nowUnix: int64): tuple[
    lo, hi, s, e: string] =
  ## The ISO days the tool was asked about, plus the two RFC3339 instants
  ## Google wants. Local midnight to local midnight+1d, so "today" means the
  ## user's today and not UTC's; the offset is today's, the same approximation
  ## Python's `replace(tzinfo=tz)` makes.
  let today = googleToday(nowUnix)
  result.s = trimDay(if start.len > 0: start else: today)
  result.e = trimDay(if finish.len > 0: finish else: result.s)
  let offset = -local(fromUnix(nowUnix)).utcOffset
  result.lo = rfc3339(result.s, offset)
  result.hi = rfc3339(nextDay(result.e), offset)

proc eventsUrl*(lo, hi: string, cap: int,
    calendarId = googleCalendarId): string =
  ## `events.list` for one calendar. `singleEvents=true` expands a recurring
  ## series into the instances that fall inside the window — without it a
  ## weekly meeting is one row and "what do I have today?" misses it. The
  ## calendar ID is percent-encoded because real IDs are email-like.
  googleCalendarApiBase & "/calendars/" & encodeUrl(calendarId) &
    "/events?" & "timeMin=" & encodeUrl(lo) & "&timeMax=" & encodeUrl(hi) &
    "&singleEvents=true&orderBy=startTime&maxResults=" & $cap

proc calendarListUrl*(pageToken = ""): string =
  ## `calendarList.list` for the signed-in user, one page at a time. The
  ## 250 page size is Google's maximum, so most accounts need exactly one
  ## call; `pageToken` follows `nextPageToken` when they do not.
  result = googleCalendarApiBase & "/users/me/calendarList?maxResults=250"
  if pageToken.len > 0:
    result &= "&pageToken=" & encodeUrl(pageToken)

proc eventLine*(ev: JsonNode): string =
  ## `title | start | attendees`, the line the model reads. An all-day event
  ## carries `start.date` and no `dateTime`; both are the answer to "when".
  let at = block:
    let withTime = ev.jget("start").jget("dateTime").getStr()
    if withTime.len > 0: withTime else: ev.jget("start").jget("date").getStr()
  var who: seq[string] = @[]
  let attendees = ev.jget("attendees")
  if attendees.kind == JArray:
    for a in attendees:
      let email = a.jget("email").getStr()
      if email.len > 0:
        who.add(email)
  # Python's `ev.get('summary', '(no title)')`: the placeholder is for a
  # MISSING title, so an event that has one (even empty) says what it has.
  let title = if ev.hasKey("summary"): ev["summary"].getStr() else: "(no title)"
  title & " | " & (if at.len > 0: at else: "?") &
    (if who.len > 0: " | " & who.join(", ") else: "")

type
  GoogleCalendarRef = object
    ## One entry from `calendarList`: the ID the events call needs and the
    ## label the model's section carries. `primary` only steers ordering;
    ## the actual ID from the list is what gets read either way.
    id: string
    label: string
    primary: bool

proc primaryFirst(calendars: seq[GoogleCalendarRef]): seq[GoogleCalendarRef] =
  ## Primary calendars first, every other calendar in list order. Stable:
  ## a second page's primary still jumps ahead of the first page's rest.
  var first, rest: seq[GoogleCalendarRef] = @[]
  for cal in calendars:
    if cal.primary:
      first.add(cal)
    else:
      rest.add(cal)
  first & rest

proc usableGoogleCalendars(doc: JsonNode): seq[GoogleCalendarRef] =
  ## The readable entries of one `calendarList` page: deleted ones skipped,
  ## ID-less ones skipped, the rest kept whether or not Google's UI shows
  ## them as selected — "read my calendars" means all of them. The label is
  ## "Primary" for the primary entry (whose summary is usually the user's
  ## email address, which the prompt does not need) and the calendar's own
  ## summary otherwise, whitespace-collapsed onto one line.
  let items = doc.jget("items")
  if items.kind != JArray:
    return @[]
  for entry in items:
    if entry.kind != JObject or entry.jget("deleted").getBool():
      continue
    let id = entry.jget("id").getStr()
    if id.len == 0:
      continue
    let isPrimary = entry.jget("primary").getBool()
    let summary = entry.jget("summary").getStr().splitWhitespace().join(" ")
    let label = if isPrimary:
      "Primary"
    elif summary.len > 0:
      summary
    else:
      id.splitWhitespace().join(" ")
    result.add(GoogleCalendarRef(id: id, label: label, primary: isPrimary))

proc fetchGoogleCalendars(fetch: GoogleHttpFn, bearer: string): tuple[
    ok: bool, calendars: seq[GoogleCalendarRef], failure: string] =
  ## Every calendar the signed-in user can see, following pagination. A
  ## failure on a later page keeps the calendars already collected (the
  ## failure rides along and is reported beside their events); a failure
  ## with nothing collected is a plain unavailable, which the caller falls
  ## back from to the `primary` alias — reading one known calendar beats
  ## reading none, and the failure stays visible above its events.
  var pageToken = ""
  var seenPageTokens: seq[string] = @[]
  var collected: seq[GoogleCalendarRef] = @[]
  while true:
    let (status, text) = fetch(calendarListUrl(pageToken), "GET", "", bearer)
    if status < 200 or status >= 300:
      return (false, primaryFirst(collected), googleCalendarUnavailablePrefix &
        " (" & errorText(status, text) & ")")
    let doc = parseObject(text)
    if doc == nil:
      return (false, primaryFirst(collected), googleCalendarUnavailablePrefix &
        " (" & errorText(status, text) & ")")
    collected.add(usableGoogleCalendars(doc))
    let nextPageToken = doc.jget("nextPageToken").getStr()
    if nextPageToken.len == 0 or nextPageToken in seenPageTokens:
      break
    seenPageTokens.add(nextPageToken)
    pageToken = nextPageToken
  result.calendars = primaryFirst(collected)
  if result.calendars.len == 0:
    result.failure = googleCalendarUnavailablePrefix &
      " (no calendars returned)"
  else:
    result.ok = true

proc listGoogleEvents*(fetch: GoogleHttpFn, home: string, nowUnix: int64,
    start = "", finish = "", limit = 20): string =
  ## One event per line, or the sentence saying why there are none. Reads
  ## every calendar `calendarList` returns — primary first, the rest in
  ## list order, each in its own labelled block when there is more than one
  ## — falling back to the `primary` alias alone when the list itself is
  ## unavailable, with that failure kept visible above whatever the alias
  ## returned. A calendar that fails on its own reads as a labelled
  ## unavailable line beside the others' events, never as an empty day.
  ## The per-calendar cap is `limit`, the same way the composed tool caps
  ## each connected source separately.
  let bearer = googleCalendarAccessToken(fetch, home, nowUnix)
  if bearer.len == 0:
    return googleCalendarHint
  let bounds = windowBounds(start, finish, nowUnix)
  let cap = max(1, min(if limit == 0: 20 else: limit, 100))
  let listed = fetchGoogleCalendars(fetch, bearer)
  var calendars = listed.calendars
  let fallbackUsed = calendars.len == 0
  if fallbackUsed:
    calendars = @[GoogleCalendarRef(id: googleCalendarId, label: "Primary",
      primary: true)]
  let multiple = not fallbackUsed and calendars.len > 1
  var blocks: seq[string] = @[]
  if listed.failure.len > 0 and not fallbackUsed:
    # A later list page failed after earlier ones landed: say so above the
    # calendars that were still read.
    blocks.add(listed.failure)
  for cal in calendars:
    let (status, text) = fetch(eventsUrl(bounds.lo, bounds.hi, cap, cal.id),
      "GET", "", bearer)
    var failure = ""
    if status < 200 or status >= 300:
      failure = googleCalendarUnavailablePrefix & " (" &
        errorText(status, text) & ")"
    else:
      let doc = parseObject(text)
      if doc == nil:
        failure = googleCalendarUnavailablePrefix & " (" &
          errorText(status, text) & ")"
      else:
        let items = doc.jget("items")
        if items.kind == JArray and items.len > 0:
          var lines: seq[string] = @[]
          for ev in items:
            lines.add(eventLine(ev))
          if multiple:
            blocks.add("[" & cal.label & "]\n" & lines.join("\n"))
          else:
            blocks.add(lines.join("\n"))
    if failure.len > 0:
      if multiple:
        blocks.add("[" & cal.label & "] " & failure)
      else:
        blocks.add(failure)
  if fallbackUsed and listed.failure.len > 0:
    # The alias read produced something (events, or an honest empty): keep
    # the listing failure visible above it. When the alias failed too, its
    # own sentence already says "unavailable" — one failure, not two.
    if blocks.len == 0 or
        not blocks[0].startsWith(googleCalendarUnavailablePrefix):
      blocks.insert(listed.failure, 0)
  if blocks.len == 0:
    return noGoogleEventsPrefix & " between " & bounds.s & " and " &
      bounds.e & "."
  blocks.join("\n\n")

proc googleCalendarSection*(fetch: GoogleHttpFn, home: string, nowUnix: int64,
    start = "", finish = "", limit = 20): string =
  ## The Google section for `list_events`, or "" when there is nothing to add.
  ## Python's empty-result filter lives here once instead of at every call
  ## site: a "no events" sentence is not a section. A failure stays visible
  ## beside any local rows, so an unavailable source never looks like a
  ## successful read.
  if not isGoogleConnected(home):
    return ""
  let found = listGoogleEvents(fetch, home, nowUnix, start, finish, limit)
  if found.startsWith(noGoogleEventsPrefix):
    return ""
  return found
