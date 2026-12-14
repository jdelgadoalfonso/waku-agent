## `browse_navigate` session store — one JSON file per session.
##
## Sessions live under `<home>/browse_sessions/<id>.json` (same `home`
## the registry already threads: `.waku` in production, a tmp dir in
## tests). Cookies are minimal name=value pairs keyed by `host|name` so
## one session can visit several hosts without leaking one host's cookie
## to another. Retention is explicit: `pruneBrowseSessions` drops files
## older than `maxAgeSec` and caps the survivors at `maxCount`.
##
## Fail-closed on ids: anything outside `[a-z0-9-]{1,64}` is refused
## before touching disk, so `../x` can never escape the sessions dir.

import std/json
import std/os
import std/algorithm
import std/strutils
import std/tables

import ./atomicwrite
import ./wire

const
  browseSessionDirName* = "browse_sessions"
  browseSessionMaxAgeSec*: int64 = 7 * 24 * 3600
  browseSessionMaxCount* = 20
  browseHistoryMax* = 50

type
  BrowseSession* = object
    id*: string
    createdUnix*: int64
    updatedUnix*: int64
    lastUrl*: string
    history*: seq[string]
    cookies*: Table[string, string]

proc validBrowseSessionId*(id: string): bool =
  ## `[a-z0-9-]{1,64}` — the only ids that ever reach disk.
  if id.len == 0 or id.len > 64:
    return false
  for c in id:
    if c notin {'a' .. 'z', '0' .. '9', '-'}:
      return false
  return true

proc sessionDir*(home: string): string =
  home / browseSessionDirName

proc sessionFile*(home, id: string): string =
  ## "" when the id is invalid, so callers fail without a path.
  if not validBrowseSessionId(id):
    return ""
  return sessionDir(home) / id & ".json"

proc newBrowseSession*(id: string, nowUnix: int64,
    url: string): BrowseSession =
  BrowseSession(id: id, createdUnix: nowUnix, updatedUnix: nowUnix,
    lastUrl: url, history: @[], cookies: initTable[string, string]())

proc saveBrowseSession*(home: string, s: BrowseSession): bool =
  if not validBrowseSessionId(s.id):
    return false
  try:
    createDir(sessionDir(home))
    var cookies = newJObject()
    for k, v in s.cookies:
      cookies[k] = %v
    let doc = %*{"id": s.id, "created": s.createdUnix,
      "updated": s.updatedUnix, "lastUrl": s.lastUrl,
      "history": s.history, "cookies": cookies}
    # AWRITES (OCR slice 3): temp+0600+rename through the one seam —
    # the cookies are never briefly world-readable under the umask, a
    # crash mid-write keeps the previous session whole, and a failed
    # permission setup is a failed save (false), never a silent true.
    atomicWriteFile(sessionFile(home, s.id), pretty(doc, 1) & "\n")
    return true
  except OSError, IOError:
    return false

proc loadBrowseSession*(home, id: string): tuple[ok: bool,
    sess: BrowseSession] =
  if not validBrowseSessionId(id):
    return (false, BrowseSession())
  let path = sessionFile(home, id)
  var doc: JsonNode
  try:
    if not fileExists(path):
      return (false, BrowseSession())
    doc = parseJson(readFile(path))
  except OSError, IOError, JsonParsingError:
    return (false, BrowseSession())
  if doc.kind != JObject:
    return (false, BrowseSession())
  var s = BrowseSession(id: id, createdUnix: 0, updatedUnix: 0,
    lastUrl: "", history: @[], cookies: initTable[string, string]())
  try:
    s.createdUnix = doc.jget("created").getBiggestInt(0)
    s.updatedUnix = doc.jget("updated").getBiggestInt(0)
    s.lastUrl = doc.jget("lastUrl").getStr("")
    let h = doc.jget("history")
    if h.kind == JArray:
      for e in h:
        if e.kind == JString:
          s.history.add(e.getStr())
    let c = doc.jget("cookies")
    if c.kind == JObject:
      for k, v in c:
        if v.kind == JString:
          s.cookies[k] = v.getStr()
  except CatchableError:
    return (false, BrowseSession())
  return (true, s)

proc cookieNameOk(name: string): bool =
  ## A cookie name that can be emitted raw after the `host|` jar key:
  ## no separators (`|`, `;`, `,`, `=`, `"`), whitespace or controls, so
  ## a crafted name cannot misattribute the pair or forge a second one
  ## in the `Cookie:` header (INJEXT).
  if name.len == 0:
    return false
  for c in name:
    if c in {' ', '|', ';', ',', '=', '"'} or ord(c) < 32 or ord(c) == 127:
      return false
  true

proc cookieValueOk(value: string): bool =
  ## A cookie value safe to emit raw: no `;` pair separator and no
  ## controls/CR/LF. `=` stays legal (base64 padding is common).
  for c in value:
    if c == ';' or ord(c) < 32 or ord(c) == 127:
      return false
  true

proc setCookieExpired(header: string): bool =
  ## Structured attribute parse: only the segments after the first `;`
  ## are attributes, each read as a trimmed `name=value`. A `Max-Age`
  ## of 0 or less expires the pair; the same substring inside the cookie
  ## value or another attribute is just text (the old whole-header
  ## substring search false-positived there and missed spaced forms).
  let segments = header.split(';')
  if segments.len < 2:
    return false
  for segment in segments[1 .. ^1]:
    let attr = segment.strip()
    let eq = attr.find('=')
    if eq < 0:
      continue
    if attr[0 ..< eq].strip().toLowerAscii() != "max-age":
      continue
    try:
      if parseInt(attr[eq + 1 .. ^1].strip()) <= 0:
        return true
    except ValueError:
      discard
  false

proc parseSetCookiePair*(header: string): tuple[name, value: string] =
  ## The pair before the first `;` (`sid=abc` from
  ## `sid=abc; Path=/; HttpOnly`). ("","") when there is no usable pair.
  let semi = header.find(';')
  let pair = (if semi >= 0: header[0 ..< semi] else: header).strip()
  let eq = pair.find('=')
  if eq <= 0:
    return ("", "")
  let name = pair[0 ..< eq].strip()
  let value = pair[eq + 1 .. ^1].strip()
  if not cookieNameOk(name) or not cookieValueOk(value):
    return ("", "")
  return (name, value)

const
  secureCookieTag* = "\x01waku-secure\x01"
  plainCookieTag* = "\x01waku-plain\x01"
    ## Jar-value markers (OCR slice 8 set the Secure one; the plain
    ## one is the followups-T3 counterpart). `search.nim`'s tagging
    ## prefixes every value it stores with exactly one of them, so
    ## the scheme-aware emission there can tell a cookie classified
    ## non-Secure at set time from a legacy pre-tag entry, which
    ## carries no marker at all. Both live here, with the jar, not
    ## just in the search layer's emission code: `cookieValueOk` has
    ## always rejected the control bytes the markers lead with, so a
    ## fresh value can never carry one by accident.

proc untagCookieValue*(value: string): tuple[value: string, secure,
    tagged: bool] =
  ## Split a stored jar value into its raw value and its marker:
  ## `(raw, secure=true, tagged=true)` for a Secure-tagged entry,
  ## `(raw, false, true)` for a plain-tagged one, and
  ## `(value, false, false)` for an untagged (legacy) entry. The one
  ## place the marker bytes are interpreted, so every emission seam
  ## reads the jar the same way.
  if value.startsWith(secureCookieTag):
    return (value[secureCookieTag.len .. ^1], true, true)
  if value.startsWith(plainCookieTag):
    return (value[plainCookieTag.len .. ^1], false, true)
  (value, false, false)

proc cookieHeaderFor*(s: BrowseSession, host: string): string =
  ## `Cookie:` value for one host (`n=v; n2=v2`, sorted, "" when none).
  let h = host.strip().toLowerAscii()
  var pairs: seq[string] = @[]
  for k, v in s.cookies:
    let bar = k.find('|')
    if bar < 0:
      continue
    # Emission is the choke point for jars loaded from disk too: a
    # stored name/value that could forge another pair (or another
    # header) is skipped, never joined raw into the `Cookie:` value.
    # Markers are read, not emitted: a Secure-tagged pair is skipped
    # here exactly as the control bytes always made it skip — this
    # proc is scheme-less, so it cannot vouch for https — while a
    # plain-tagged pair emits its raw value, and an untagged legacy
    # pair emits as it always has (scheme-gating legacy entries is
    # `search.sessionCookieHeader`'s job, which knows the URL).
    let (rawValue, secureTagged, _) = untagCookieValue(v)
    if secureTagged:
      continue
    let name = k[bar + 1 .. ^1]
    if k[0 ..< bar] == h and rawValue.len > 0 and cookieNameOk(name) and
        cookieValueOk(rawValue):
      pairs.add(name & "=" & rawValue)
  pairs.sort()
  return pairs.join("; ")

proc applySetCookies*(s: var BrowseSession, host: string,
    setCookies: seq[string]) =
  ## Fold `Set-Cookie` header values into the jar for `host`.
  ## Empty values and `Max-Age=0` delete instead of storing.
  let h = host.strip().toLowerAscii()
  if h.len == 0:
    return
  for c in h:
    # A `|` here would forge the `host|name` jar key's boundary.
    if c == '|' or ord(c) <= 32 or ord(c) == 127:
      return
  for header in setCookies:
    let (name, value) = parseSetCookiePair(header)
    if name.len == 0:
      continue
    let key = h & "|" & name
    if value.len == 0 or setCookieExpired(header):
      s.cookies.del(key)
    else:
      s.cookies[key] = value

proc recordBrowseVisit*(s: var BrowseSession, url: string, nowUnix: int64) =
  s.lastUrl = url
  s.updatedUnix = nowUnix
  s.history.add(url)
  if s.history.len > browseHistoryMax:
    s.history = s.history[^browseHistoryMax .. ^1]

proc pruneBrowseSessions*(home: string, nowUnix: int64,
    maxAgeSec: int64 = browseSessionMaxAgeSec,
    maxCount: int = browseSessionMaxCount): int =
  ## Drop sessions older than `maxAgeSec` (by `updated`), then cap at
  ## `maxCount` oldest-first. Returns files removed. Missing dir is 0.
  let dir = sessionDir(home)
  if not dirExists(dir):
    return 0
  var entries: seq[(string, int64)] = @[]
  for kind, path in walkDir(dir):
    if kind != pcFile or not path.endsWith(".json"):
      continue
    # AWRITES (OCR slice 3): an entry prune cannot read — IO error,
    # permission, truncated or corrupt bytes — is SKIPPED, never
    # deleted. Retention is not corruption cleanup: a transient read
    # failure must not turn into permanent session loss.
    var doc: JsonNode
    try:
      doc = parseJson(readFile(path))
    except OSError, IOError, JsonParsingError:
      continue
    if doc.kind != JObject:
      continue
    entries.add((path, doc.jget("updated").getBiggestInt(0)))
  entries.sort(proc(a, b: (string, int64)): int = cmp(a[1], b[1]))
  var alive: seq[(string, int64)] = @[]
  for (path, updated) in entries:
    if nowUnix - updated > maxAgeSec:
      try:
        removeFile(path)
        inc result
      except OSError:
        alive.add((path, updated))
    else:
      alive.add((path, updated))
  while alive.len > maxCount:
    let (path, _) = alive[0]
    alive.delete(0)
    try:
      removeFile(path)
      inc result
    except OSError:
      discard
