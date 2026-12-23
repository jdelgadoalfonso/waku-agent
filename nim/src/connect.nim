## `waku connect <name>` — sign in to an integration that needs your browser.
##
## Port of `waku/connect.py` plus the three connector entries
## (`google_calendar.connect`, `waku_memory.connect`, `treg.connect`). Signing in opens a
## browser and waits for a click, so it is the one step a turn must never
## take on its own: exactly three doors, the CLI here and `/connect` in the
## dashboard chat (the chat door arrives with the slash-command table —
## chat turns still run `/connect x` as a plain turn).
##
## Every browser/network step is an injected seam (`GoogleSeams`,
## `MemorySignInFn`); tests never open either. The binary wires the live
## adapters in `waku.runConnectCmd`, reusing `mcp`'s browser, loopback and
## OAuth pieces the way `runMcpCmd` does.
##
## Two deliberate divergences: there is no `pip install` gate (the single
## binary has no optional extras — MCP is always aboard, so the
## waku-memory `[mcp]`-missing branch has nothing to say), and episodes
## stay out of it (no `notion` mode anywhere in this port).

import std/asynchttpserver
import std/asyncdispatch
import std/httpclient
import std/json
import std/net
import std/os
import std/strutils
import std/times
import std/uri

import ./atomicwrite
import ./google_auth
import ./http
import ./mcp
import ./wire

const
  connectorNames* = ["google", "waku-memory", "treg", "engram"]
    ## What `waku connect` accepts, in registry order.

  googleScope* = "https://www.googleapis.com/auth/calendar.events.readonly"
    ## The read scope that lets the calendar client read events on a known
    ## calendar, alongside the write scope below.

  googleWriteScope* = "https://www.googleapis.com/auth/calendar.events"
    ## The write scope `events.insert` needs for `create_event`'s Google sync.
    ## Requested unconditionally with the read scopes: the connect flow is
    ## the Google feature setup, so an existing token re-consents once.

  googleCalendarListScope* =
    "https://www.googleapis.com/auth/calendar.readonly"
    ## The metadata scope `calendarList.list` requires to enumerate the
    ## user's calendars, so the read can cover all of them instead of only
    ## the `primary` alias it already knows.

  gmailScopes* = @["https://www.googleapis.com/auth/gmail.readonly",
    "https://www.googleapis.com/auth/gmail.send"]
    ## Gmail parity, deliberately scope-only: this binary carries no Gmail
    ## tools (the row in `integrations.nim` plus these scopes is the whole
    ## port, and `docs/status.md` declares the asymmetry), but a sign-in here
    ## must not leave the same home unable to read mail once the Python side
    ## asks. Sending still needs WAKU_GMAIL_SEND there.

  googleAuthUri* = "https://accounts.google.com/o/oauth2/auth"
  googleTokenUri* = "https://oauth2.googleapis.com/token"
    ## Defaults when `credentials.json` names no URIs (same values as the
    ## empty bundled config in `google_calendar.py`).

  memoryName* = "waku_memory"
  memoryUrl* = "https://api.waku.one/mcp"
  memoryDocs* = "https://www.waku.one/docs"
    ## Where the same memory lives for the other agents, named in every
    ## waku-memory reply like Python's `DOCS`.
  retiredHosts* = ["d1o2fv4416yi84.cloudfront.net"]
    ## The host Waku Memory answered on before 2026-08-29: it now refuses
    ## clients, so a config copied from the old README is moved, not failed.

  tregName* = "treg"
  tregUrl* = "https://treg.to/mcp/"
  tregDocs* = "https://treg.to"
    ## Live external data for research (search, companies, people, social,
    ## ads, the web), billed to your own treg account. Named in every
    ## treg reply like Python's `DOCS`.
  tregWhat* = "Live data for research: search, companies, people, " &
    "social, ads and the web."
    ## Port of Python's `WHAT`, shown on the Connections card.

  engramName* = "engram"
  engramDocs* = "local `engram mcp` over stdio; no sign-in, no key."
    ## Engram is the local alternative to the hosted Waku Memory: the same
    ## `engram_mem_*` tools the brain/report paths already look for.

proc connectUsage*(): string =
  ## What to run. Unknown names land here with exit 1, like Python.
  "Usage: waku connect <name>  —  available: " & connectorNames.join(", ") & "."

proc connectUnknown*(name: string): string =
  ## The unknown-name reply: what failed plus the usage, like Python.
  "Nothing called '" & name & "' to connect. " & connectUsage()

type
  GoogleLoopback* = object
    port*: int
      ## The port the redirect listener ALREADY holds — never a guess.
    wait*: proc(): string {.closure.}
      ## Serve the one redirect on 127.0.0.1 and return its target
      ## (`/?code=...`), or "" when no browser came back before the deadline.
  ListenGoogleLoopbackFn* = proc(): GoogleLoopback {.closure.}
    ## Bind the redirect listener NOW, before any browser opens (port 0 =
    ## any free one, exactly what Python's `run_local_server(port=0)` does).
    ## Raises `IOError` only when the system refuses the bind.
  GoogleExchangeFn* = proc(tokenUri, body: string): tuple[ok: bool,
      doc: JsonNode] {.closure.}
    ## POST the code for tokens: `(true, response)` or `(false, {})`.
  GoogleSeams* = object
    openBrowser*: BrowserFn
    listenLoopback*: ListenGoogleLoopbackFn
    exchange*: GoogleExchangeFn
    nowUnix*: int64
    randInt*: RandIntFn
      ## Draws for the OAuth `state` and the PKCE verifier. Nil means
      ## `liveRandInt` — the production wiring in `waku.nim` and the
      ## dashboard builds its seams without one, and the flow falls
      ## back to the OS CSPRNG; tests pin a deterministic draw.
  MemorySignInFn* = proc(home, name: string): tuple[ok: bool, msg: string,
      identity: string] {.closure.}
    ## The `mcp_cli.sign_in` step: `(ok, message, signed-in account)`.

proc callbackCode*(target: string): (bool, string) =
  ## The `code=` (or `error=`) out of a loopback redirect target.
  let q = target.find('?')
  let query = if q >= 0: target[q + 1 .. ^1] else: target
  for part in query.split('&'):
    let eq = part.find('=')
    if eq <= 0:
      continue
    let key = decodeUrl(part[0 ..< eq])
    if key == "code":
      return (true, decodeUrl(part[eq + 1 .. ^1]))
    if key == "error":
      return (false, decodeUrl(part[eq + 1 .. ^1]))
  return (false, "")

proc callbackState*(target: string): string =
  ## The `state=` out of a loopback redirect target, "" when absent.
  ## The caller compares it against the state it issued for this
  ## attempt (OAUTH): a missing or forged state fails closed before
  ## any token exchange.
  let q = target.find('?')
  let query = if q >= 0: target[q + 1 .. ^1] else: target
  for part in query.split('&'):
    let eq = part.find('=')
    if eq <= 0:
      continue
    if decodeUrl(part[0 ..< eq]) == "state":
      return decodeUrl(part[eq + 1 .. ^1])
  ""

proc googleClient*(home: string): tuple[found: bool, client: JsonNode,
    source: string] =
  ## The OAuth client: your own `.waku/credentials.json` wins (it replaces
  ## the client configuration only, never the permissions); otherwise the
  ## bundled client — which ships unconfigured (empty id/secret), so a
  ## checkout without your file answers honestly instead of opening a
  ## browser that Google would refuse.
  let own = home / "credentials.json"
  if fileExists(own):
    try:
      let doc = parseJson(readFile(own))
      for section in ["installed", "web"]:
        let client = doc.jget(section)
        if client.kind == JObject and
            client.jget("client_id").getStr().len > 0:
          return (true, client, "credentials.json override")
    except JsonParsingError, IOError:
      discard
    return (false, newJNull(), "")
  return (false, newJNull(), "")

proc googleConsentScopes*(): seq[string] =
  ## What one consent asks for: the calendar read/write scopes (events,
  ## calendar.events write, and calendar metadata) plus Gmail's, so a single
  ## click covers both capabilities. A token minted before the metadata or
  ## write scopes existed keeps reading through the `primary` fallback; its
  ## inserts fail with 403 until the user reconnects.
  @[googleScope, googleWriteScope, googleCalendarListScope] & gmailScopes


proc googleAuthUrl*(client: JsonNode, redirectUri: string,
    state = "", challenge = ""): string =
  ## The consent URL for the loopback flow (offline scope, so the cached
  ## token carries a refresh token). OAUTH (OCR slice 3): `state` binds
  ## the callback to this attempt and the S256 `challenge` binds the
  ## exchange to this browser run (PKCE) — both omitted only by callers
  ## that predate the flow. An `auth_uri` from `credentials.json` that
  ## is not on Google's https allowlist falls back to Google's own
  ## endpoint instead of opening the browser wherever a tampered file
  ## points.
  let authUri = block:
    let u = client.jget("auth_uri").getStr()
    if u.len > 0 and googleAuthEndpointOk(u): u else: googleAuthUri
  result = authUri & "?client_id=" &
    encodeUrl(client.jget("client_id").getStr()) &
    "&redirect_uri=" & encodeUrl(redirectUri) &
    "&response_type=code&scope=" & encodeUrl(googleConsentScopes().join(" ")) &
    "&access_type=offline&prompt=consent"
  if state.len > 0:
    result &= "&state=" & encodeUrl(state)
  if challenge.len > 0:
    result &= "&code_challenge=" & encodeUrl(challenge) &
      "&code_challenge_method=S256"

proc googleExchangeBody*(client: JsonNode, code, redirectUri: string,
    verifier = ""): string =
  ## The `application/x-www-form-urlencoded` code-for-token POST body.
  ## The PKCE `code_verifier` rides here — back-channel only, never
  ## through the browser (OAUTH, OCR slice 3).
  result = "code=" & encodeUrl(code) &
    "&client_id=" & encodeUrl(client.jget("client_id").getStr()) &
    "&client_secret=" & encodeUrl(client.jget("client_secret").getStr()) &
    "&redirect_uri=" & encodeUrl(redirectUri) &
    "&grant_type=authorization_code"
  if verifier.len > 0:
    result &= "&code_verifier=" & encodeUrl(verifier)

proc googleConnect*(home: string, seams: GoogleSeams): string =
  ## Open the browser, get consent, cache the token — the ONE place a
  ## browser window may appear, never mid-turn. Mirrors
  ## `google_calendar.connect` message for message.
  let (found, client, source) = googleClient(home)
  if not found:
    return "Google Calendar's bundled OAuth client is not configured " &
      "yet. Add .waku/credentials.json to use your own Desktop " &
      "OAuth client."
  let tokenUri = block:
    let u = client.jget("token_uri").getStr()
    if u.len > 0: u else: googleTokenUri
  # OAUTH (OCR slice 3): the token endpoint from credentials.json is
  # untrusted until validated — the exchange POSTs the client secret
  # there. Refused before the listener binds or any browser opens.
  if not googleTokenEndpointOk(tokenUri):
    return "Google sign-in failed or was cancelled (untrusted token " &
      "endpoint). Nothing was saved."
  # The listener holds its port BEFORE the browser exists, so the redirect
  # URI is a fact, not a hope. That is what keeps this to ONE window: a
  # consent page can never be asked twice, because there is nothing left to
  # retry — a port that cannot be bound fails here, before any browser.
  let listener = block:
    try:
      seams.listenLoopback()
    except IOError as exc:
      return "Google sign-in failed or was cancelled (" & exc.msg &
        "). Nothing was saved."
  let redirectUri = "http://localhost:" & $listener.port
  # OAUTH (OCR slice 3): a fresh state + PKCE pair per attempt. The
  # state comes back on the redirect and is verified before any
  # exchange; the verifier never leaves this process except in the
  # back-channel POST. Google's installed-app flow carries both
  # (`code_challenge` S256 is supported — same helpers as mcp.nim's
  # OAuth flow).
  let rng = if seams.randInt.isNil: liveRandInt else: seams.randInt
  let attemptState = randomToken(32, rng)
  let verifier = randomToken(64, rng)
  if not seams.openBrowser(googleAuthUrl(client, redirectUri,
      attemptState, pkceChallenge(verifier))):
    return "Google sign-in failed or was cancelled (no browser). " &
      "Nothing was saved."
  let target = listener.wait()
  if target.len == 0:
    return "Google sign-in failed or was cancelled. Nothing was saved."
  let (ok, codeOrError) = callbackCode(target)
  if not ok:
    return "Google sign-in failed or was cancelled" &
      (if codeOrError.len > 0: " (" & codeOrError & ")" else: "") &
      ". Nothing was saved."
  if callbackState(target) != attemptState:
    return "Google sign-in failed or was cancelled (state mismatch). " &
      "Nothing was saved."
  let (exchanged, doc) = seams.exchange(tokenUri,
    googleExchangeBody(client, codeOrError, redirectUri, verifier))
  if not exchanged or doc.kind != JObject or
      doc.jget("access_token").getStr().len == 0:
    return "Google sign-in failed or was cancelled (token refused). " &
      "Nothing was saved."
  # The cached shape mirrors `Credentials.to_json`: the token, the
  # refresh, where it came from and when it dies — everything a later
  # reader needs without reopening a browser.
  var expiresIn: int64 = 3600
  let ei = doc.jget("expires_in")
  if ei.kind == JInt:
    expiresIn = ei.getBiggestInt()
  elif ei.kind == JFloat:
    expiresIn = int64(ei.getFloat())
  let record = %*{"token": doc.jget("access_token").getStr(),
    "refresh_token": doc.jget("refresh_token").getStr(),
    "token_uri": tokenUri,
    "client_id": client.jget("client_id").getStr(),
    "client_secret": client.jget("client_secret").getStr(),
    "scopes": googleConsentScopes(), "expiry": seams.nowUnix + expiresIn}
  let path = home / "google-token.json"
  let mailPath = home / "gmail-token.json"
  # AWRITES (OCR slice 3): both replacements are staged privately
  # (0600 temps beside their targets) before either is published, so
  # a failure while preparing saves nothing, and a failure between
  # the two renames is reported as the partial save it is — the old
  # sequential truncating writes could halve a valid token file and
  # still claim "Nothing was saved".
  var stageGoogle = ""
  var stageMail = ""
  var published = 0
  try:
    createDir(home)
    stageGoogle = stageAtomicWrite(path, $record)
    stageMail = stageAtomicWrite(mailPath, $record)
    # Mail gets its own copy. `gmail.nim` reads `gmail-token.json` and never
    # the calendar's file, so deleting one file revokes that capability alone.
    # Python runs a SECOND consent for mail; the port's single consent already
    # asks for both scopes, so the copy is the whole difference (design D3).
    publishAtomicWrite(stageGoogle, path)
    inc published
    stageGoogle = ""
    publishAtomicWrite(stageMail, mailPath)
    inc published
    stageMail = ""
  except IOError, OSError:
    let exc = getCurrentException()
    if stageGoogle.len > 0:
      discardStage(stageGoogle)
    if stageMail.len > 0:
      discardStage(stageMail)
    if published > 0:
      return "Google sign-in failed or was cancelled (" & exc.msg &
        "). A token file may have been saved — check " & path & "."
    return "Google sign-in failed or was cancelled (" & exc.msg &
      "). Nothing was saved."
  return "Google connected (via " & source & "): calendar read/write, " &
    "plus the mail scopes the Gmail tools use. Token cached at " & path &
    " (mail in " & mailPath & ")."

proc addMemoryServer*(home: string): tuple[status: string, spec: JsonNode] =
  ## Make sure `mcp.json` names Waku Memory: "added", "present", "moved"
  ## (a retired address is updated) or "conflict" (a `waku_memory` entry
  ## pointing elsewhere on purpose is left alone).
  let config = home / "mcp.json"
  var data = %*{"servers": newJArray()}
  if fileExists(config):
    try:
      data = parseJson(readFile(config))
    except JsonParsingError:
      raise newException(ValueError,
        config & " is not valid JSON — fix it or move it aside, then run again.")
  if data.kind != JObject:
    data = %*{"servers": newJArray()}
  if data.jget("servers").kind != JArray:
    data["servers"] = newJArray()
  let servers = data["servers"]
  for spec in servers:
    if spec.jget("url").getStr().strip(chars = {'/'}) == memoryUrl:
      return ("present", spec)
  for spec in servers:
    if spec.jget("name").getStr() != memoryName:
      continue
    let url = spec.jget("url").getStr()
    var retired = false
    for host in retiredHosts:
      if host in url:
        retired = true
    if retired:
      spec["url"] = %memoryUrl
      atomicWriteFile(config, pretty(data, 2) & "\n")
      return ("moved", spec)
    return ("conflict", spec)
  let spec = %*{"name": memoryName, "url": memoryUrl, "oauth": true}
  servers.add(spec)
  createDir(home)
  atomicWriteFile(config, pretty(data, 2) & "\n")
  return ("added", spec)

proc memoryConnect*(home: string, signIn: MemorySignInFn): string =
  ## Add the server, then sign in — message for message with
  ## `waku_memory.connect`. Reads files only until the sign-in itself,
  ## so a dry listing never opens a browser.
  let elsewhere = "To use the same memory in Claude Code, Codex or Grok " &
    "Bot: " & memoryDocs
  var status = ""
  var spec = newJNull()
  try:
    (status, spec) = addMemoryServer(home)
  except ValueError as exc:
    return exc.msg
  let config = home / "mcp.json"
  if status == "conflict":
    return "'" & memoryName & "' in " & config & " already points at " &
      spec.jget("url").getStr() & ", not " & memoryUrl & ". " &
      "Change it there if you meant the hosted Waku Memory."
  let done = case status
    of "added": "Added Waku Memory to " & config & ". "
    of "moved": "Moved '" & memoryName & "' to " & memoryUrl &
      "; the old address refuses clients. "
    else: ""
  if spec.jget("auth_env").getStr().len > 0:
    return done & "Waku Memory is set up as '" & memoryName &
      "', using the API key in $" & spec.jget("auth_env").getStr() &
      ". Restart Waku to load its tools. " & elsewhere
  let token = authFilePath(home, memoryName)
  if fileExists(token) and status == "present":
    return "Waku Memory is already connected as " &
      mcpIdentity(token, toUnix(getTime())) &
      ". To switch accounts: waku mcp login " & memoryName & ". " & elsewhere
  let (ok, msg, identity) = signIn(home, memoryName)
  if not ok:
    return done & msg.strip() & " Help: " & memoryDocs
  return done & "Connected to Waku Memory as " & identity & ". " &
    "Restart Waku to load its tools (waku_memory_*). " & elsewhere

proc tregState*(home: string): tuple[state: string, detail: string] =
  ## Port of `treg.state`: where treg stands — "connected",
  ## "not_signed_in" or "not_added" — plus a detail line. Files only,
  ## so the Connections page can ask on every poll and never opens a
  ## browser. No `[mcp]` gate: the single binary always carries MCP (the
  ## same divergence `tregConnect` documents). The server is the one at
  ## the URL, or the one named treg wherever it points: a hosted
  ## container's relay entry carries the platform token in `auth_env`,
  ## and that is connected.
  let config = home / "mcp.json"
  var servers = newJArray()
  if fileExists(config):
    try:
      servers = parseJson(readFile(config)).jget("servers")
    except JsonParsingError:
      return ("not_added", config & " is not valid JSON")
  if servers.kind != JArray:
    return ("not_added", config & " is not valid JSON")
  var spec = newJNull()
  for s in servers:
    if s.kind == JObject and s.jget("url").getStr().strip(
        chars = {'/'}) == tregUrl.strip(chars = {'/'}):
      spec = s
      break
  if spec.kind != JObject:
    for s in servers:
      if s.kind == JObject and s.jget("name").getStr() == tregName:
        spec = s
        break
  if spec.kind != JObject:
    return ("not_added", "")
  if spec.jget("auth_env").getStr().len > 0:
    return ("connected",
      "using the key in $" & spec.jget("auth_env").getStr())
  if not spec.jget("oauth").getBool(false):
    return ("connected", "")
  let token = authFilePath(home, spec.jget("name").getStr())
  if not fileExists(token):
    return ("not_signed_in", "")
  return ("connected", "as " & mcpIdentity(token, toUnix(getTime())))

proc tregCard*(home: string): JsonNode =
  ## Port of `treg.card`: treg's card on the Connections page and the
  ## `mcp_connections` payload key the tab reads from `/api/data`.
  let (where, detail) = tregState(home)
  %*{"key": tregName, "name": "treg", "group": "Search & " &
    "Observability", "what": tregWhat, "state": where,
    "detail": detail}

proc addTregServer*(home: string): tuple[status: string, spec: JsonNode] =
  ## Make sure `mcp.json` names treg: "added", "present" (already there,
  ## under any name — the URL is the identity) or "conflict" (a `treg`
  ## entry pointing elsewhere on purpose, like a hosted container's relay,
  ## is left alone). No retired-address move: treg has no retired host.
  let config = home / "mcp.json"
  var data = %*{"servers": newJArray()}
  if fileExists(config):
    try:
      data = parseJson(readFile(config))
    except JsonParsingError:
      raise newException(ValueError,
        config & " is not valid JSON — fix it or move it aside, then run again.")
  if data.kind != JObject:
    data = %*{"servers": newJArray()}
  if data.jget("servers").kind != JArray:
    data["servers"] = newJArray()
  let servers = data["servers"]
  for spec in servers:
    if spec.jget("url").getStr().strip(chars = {'/'}) ==
        tregUrl.strip(chars = {'/'}):
      return ("present", spec)
  for spec in servers:
    if spec.jget("name").getStr() != tregName:
      continue
    return ("conflict", spec)
  let spec = %*{"name": tregName, "url": tregUrl, "oauth": true}
  servers.add(spec)
  createDir(home)
  atomicWriteFile(config, pretty(data, 2) & "\n")
  return ("added", spec)

proc tregConnect*(home: string, signIn: MemorySignInFn): string =
  ## Add the server, then sign in — message for message with
  ## `treg.connect`. Same shape as `memoryConnect` (the `mcp_cli.sign_in`
  ## step signs both in); only the names, the docs and the billing line
  ## differ. Reads files only until the sign-in itself, so a dry listing
  ## never opens a browser.
  var status = ""
  var spec = newJNull()
  try:
    (status, spec) = addTregServer(home)
  except ValueError as exc:
    return exc.msg
  let config = home / "mcp.json"
  if status == "conflict":
    return "'" & tregName & "' in " & config & " already points at " &
      spec.jget("url").getStr() & ", not " & tregUrl & ". " &
      "Change it there if you meant your own treg account."
  let done = if status == "added": "Added treg to " & config & ". "
    else: ""
  if spec.jget("auth_env").getStr().len > 0:
    return done & "treg is set up as '" & spec.jget("name").getStr() &
      "', using the key in $" & spec.jget("auth_env").getStr() &
      ". Restart Waku to load its tools."
  let name = spec.jget("name").getStr()
  let token = authFilePath(home, name)
  if fileExists(token) and status == "present":
    return "treg is already connected as " &
      mcpIdentity(token, toUnix(getTime())) &
      ". To switch accounts: waku mcp login " & name & "."
  let (ok, msg, identity) = signIn(home, name)
  if not ok:
    return done & msg.strip() & " Help: " & tregDocs
  return done & "Connected to treg as " & identity & ". " &
    "Restart Waku to load its tools (treg_*). treg bills your own account."

proc addEngramServer*(home: string): tuple[status: string, spec: JsonNode] =
  ## Make sure `mcp.json` names the local Engram server: "added", "present"
  ## (already there) or "conflict" (an `engram` entry pointing elsewhere on
  ## purpose is left alone). Stdio only, no OAuth, no key: the binary speaks
  ## `engram mcp` on this machine, the same transport `mcp.nim` already
  ## probed live against.
  let config = home / "mcp.json"
  var data = %*{"servers": newJArray()}
  if fileExists(config):
    try:
      data = parseJson(readFile(config))
    except JsonParsingError:
      raise newException(ValueError,
        config & " is not valid JSON — fix it or move it aside, then run again.")
  if data.kind != JObject:
    data = %*{"servers": newJArray()}
  if data.jget("servers").kind != JArray:
    data["servers"] = newJArray()
  let servers = data["servers"]
  for spec in servers:
    if spec.jget("name").getStr() != engramName:
      continue
    if spec.jget("command").getStr() == "engram":
      return ("present", spec)
    return ("conflict", spec)
  let spec = %*{"name": engramName, "command": "engram", "args": ["mcp"]}
  servers.add(spec)
  createDir(home)
  atomicWriteFile(config, pretty(data, 2) & "\n")
  return ("added", spec)

proc engramConnect*(home: string): string =
  ## Add the local server, no browser: Engram needs no sign-in.
  var status = ""
  var spec = newJNull()
  try:
    (status, spec) = addEngramServer(home)
  except ValueError as exc:
    return exc.msg
  let config = home / "mcp.json"
  if status == "conflict":
    return "'" & engramName & "' in " & config & " already points elsewhere, " &
      "not at local `engram mcp`. " &
      "Change it there if you meant the local Engram server."
  let done = if status == "added": "Added Engram to " & config & ". "
    else: ""
  return done & "Engram is set up as '" & engramName &
    "' (" & engramDocs & "). " &
    "Restart Waku to load its tools (engram_mem_*)."

proc connectIntegration*(name, home: string, google: GoogleSeams,
    signIn: MemorySignInFn): string =
  ## One connector's reply for a KNOWN name; unknown names stay with
  ## `connectUnknown` (usage + exit 1), like Python.
  case name.strip().toLowerAscii()
  of "google":
    return googleConnect(home, google)
  of "waku-memory":
    return memoryConnect(home, signIn)
  of "treg":
    return tregConnect(home, signIn)
  of "engram":
    return engramConnect(home)
  else:
    return connectUnknown(name)

proc cliConnect*(argv: seq[string], home: string, google: GoogleSeams,
    signIn: MemorySignInFn): tuple[msg: string, code: int] =
  ## `waku connect` exit codes, like Python: usage/unknown → 1, a
  ## connector's own reply (even a refusal sentence) → 0.
  if argv.len == 0:
    return (connectUsage(), 1)
  let name = argv[0].strip().toLowerAscii()
  if name notin connectorNames:
    return (connectUnknown(argv[0]), 1)
  createDir(home)
  return (connectIntegration(name, home, google, signIn), 0)

proc listenGoogleLoopbackLive*(): GoogleLoopback =
  ## The live redirect listener: bind NOW, then hand back the port and the
  ## wait. Binding first is the whole point — Python's `run_local_server`
  ## does the same, and a port that was only *probed* as free can be taken
  ## before the redirect lands. Real socket — never a test seam.
  var server = newAsyncHttpServer()
  var target = ""
  proc onReq(req: Request) {.async.} =
    # OAUTH (OCR slice 3): only the redirect path ends the wait. The
    # redirect URI is the bare loopback origin, so Google lands on
    # "/"; anything else (a scanner, a favicon, a curious local page)
    # is answered 404 and the listener keeps serving until the real
    # callback or the deadline — the mcp.nim callback rule.
    if req.url.path != "/":
      await req.respond(Http404, "not found")
      return
    let got = req.url.path &
      (if req.url.query.len > 0: "?" & req.url.query else: "")
    target = got
    await req.respond(Http200, "<html><body>You signed in — back to the " &
      "terminal.</body></html>",
      newHttpHeaders([("Content-Type", "text/html; charset=utf-8")]))
    server.close()
  proc watchdog() {.async.} =
    await sleepAsync(300 * 1000)
    server.close()
  try:
    server.listen(Port(0), "127.0.0.1")
  except OSError as exc:
    raise newException(IOError,
      "no free loopback port for the sign-in redirect (" & exc.msg & ")")
  let port = int(server.getPort())
  asyncCheck watchdog()
  return GoogleLoopback(port: port, wait: proc(): string =
    # The accept loop ends when the server is closed: the redirect arrived
    # (answered above) or the 300s deadline passed. Either way the close is
    # not a failure — `target` is what says whether a code came back. The
    # old shape used `serve()`, whose own close surfaced as an OSError and
    # was misreported as "port is in use" AFTER a successful sign-in.
    try:
      while true:
        waitFor server.acceptRequest(onReq)
    except CatchableError:
      discard
    target)

proc exchangeGoogleLive*(tokenUri, body: string): tuple[ok: bool,
    doc: JsonNode] =
  ## The live code-for-token POST, through `http.nim`'s capped seam
  ## so a `-d:wakuTls` build carries the context (and the default
  ## build refuses `https://` before any byte goes out). Real socket
  ## — never called in tests.
  ##
  ## NETBOUNDS (OCR follow-ups slice B): the scheme is validated
  ## before any dial — the form body carries the client secret and
  ## the PKCE verifier, so a `gopher://` token URI used to receive
  ## them over plain HTTP. The body is read capped-and-streaming
  ## (past `httpBodyCap` refuses), single-hop (`maxRedirects = 0`:
  ## a 307 hop would re-send the secret body to a new host), and
  ## the client closes in `cappedFetch`'s bare finally. The 4xx/5xx
  ## relay preserves `postContent` semantics (it raised
  ## `HttpRequestError` with the status line, which the catch below
  ## reads as `(false, null)` — the same answer, the same channel).
  try:
    requireHttpScheme(tokenUri)
    let headers = newHttpHeaders(
      [("Content-Type", "application/x-www-form-urlencoded")])
    let r = cappedFetch(tokenUri, "POST", body, headers,
      timeoutMs = 30 * 1000, maxRedirects = 0)
    if r.status in 400 .. 599:
      raise newException(HttpRequestError, r.statusLine)
    if r.truncated:
      raise newException(ValueError,
        "response body exceeds the " & $httpBodyCap & " byte cap")
    let doc = parseJson(r.text)
    if doc.kind == JObject and doc.jget("access_token").getStr().len > 0:
      return (true, doc)
    return (false, newJNull())
  except CatchableError:
    return (false, newJNull())
