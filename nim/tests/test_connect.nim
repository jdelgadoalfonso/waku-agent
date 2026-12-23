## `waku connect` tests: dispatcher exit codes plus both connectors with
## stubbed seams. Offline only: temp homes, no browser, no outside socket —
## the live listeners run on 127.0.0.1 when a test asks for one.

import std/httpclient
import std/json
import std/os
import std/strutils
import std/typedthreads
import std/unittest
import std/uri

import ../src/connect
import ../src/mcp

proc freshHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc googleSeams(exchangeDoc: JsonNode, target = "/?code=abc"): GoogleSeams =
  # OAUTH (slice 3): the flow issues a per-attempt state (and PKCE
  # verifier) from the injected rand draw — pinned to 0 here, so the
  # state is 32 x pkceAlphabet[0] = "A"*32, and a code callback echoes
  # it back like the real redirect does. Assertions below are unchanged.
  GoogleSeams(
    openBrowser: proc(url: string): bool = true,
    listenLoopback: proc(): GoogleLoopback = GoogleLoopback(port: 45678,
      wait: proc(): string =
        if "code=" in target and "state=" notin target:
          target & "&state=" & "A".repeat(32)
        else:
          target),
    exchange: proc(tokenUri, body: string): tuple[ok: bool,
      doc: JsonNode] = (true, exchangeDoc),
    randInt: proc(maxExclusive: int): int = 0,
    nowUnix: 1700000000)

var browserThread: Thread[string]

proc hitLoopback(url: string) {.thread.} =
  ## Play the browser: one request to the redirect URI, like the real click.
  var client = newHttpClient(timeout = 5000)
  try:
    discard client.getContent(url)
  except CatchableError:
    discard
  client.close()

proc memorySignIn(ok: bool, msg = "", identity = ""): MemorySignInFn =
  result = proc(home, name: string): tuple[ok: bool, msg: string,
    identity: string] = (ok, msg, identity)

suite "connect dispatcher":
  test "no args prints usage and exits 1":
    let (msg, code) = cliConnect(@[], freshHome("waku-connect-noargs"),
      googleSeams(newJNull()), memorySignIn(true))
    assert "google" in msg and "waku-memory" in msg and "treg" in msg
    assert code == 1

  test "unknown names say what is available and exit 1":
    let (msg, code) = cliConnect(@["nope"], freshHome("waku-connect-unknown"),
      googleSeams(newJNull()), memorySignIn(true))
    assert "Nothing called 'nope'" in msg
    assert "google" in msg
    assert code == 1

  test "names match case-insensitively":
    let (msg, code) = cliConnect(@["Google"],
      freshHome("waku-connect-case"), googleSeams(newJNull()),
      memorySignIn(true))
    assert code == 0
    assert "bundled OAuth client is not configured" in msg

suite "connect google":
  test "without credentials.json the bundled client answers honestly":
    let home = freshHome("waku-connect-google-bare")
    let msg = googleConnect(home, googleSeams(newJNull()))
    assert "bundled OAuth client is not configured" in msg
    assert "credentials.json" in msg
    assert not fileExists(home / "google-token.json")
    assert not fileExists(home / "gmail-token.json")

  test "a cancelled browser saves nothing":
    let home = freshHome("waku-connect-google-cancel")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    var seams = googleSeams(newJNull(), "/?error=access_denied")
    let msg = googleConnect(home, seams)
    assert "cancelled" in msg
    assert "access_denied" in msg
    assert "Nothing was saved" in msg
    assert not fileExists(home / "google-token.json")
    assert not fileExists(home / "gmail-token.json")

  test "a refused exchange saves nothing":
    let home = freshHome("waku-connect-google-refused")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    let seams = GoogleSeams(
      openBrowser: proc(url: string): bool = true,
      listenLoopback: proc(): GoogleLoopback = GoogleLoopback(port: 45678,
        wait: proc(): string = "/?code=abc&state=" & "A".repeat(32)),
      exchange: proc(tokenUri, body: string): tuple[ok: bool,
        doc: JsonNode] = (false, newJNull()),
      randInt: proc(maxExclusive: int): int = 0,
      nowUnix: 1700000000)
    let msg = googleConnect(home, seams)
    assert "token refused" in msg
    assert not fileExists(home / "google-token.json")
    assert not fileExists(home / "gmail-token.json")

  test "consent caches the token and names the source":
    let home = freshHome("waku-connect-google-ok")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    let doc = %*{"access_token": "ya", "refresh_token": "rt",
                  "expires_in": 3600}
    let msg = googleConnect(home, googleSeams(doc))
    assert "connected (via credentials.json override)" in msg
    assert "google-token.json" in msg
    assert "read-only" notin msg
    assert "write" in msg.toLowerAscii()
    let cached = parseJson(readFile(home / "google-token.json"))
    assert cached["token"].getStr() == "ya"
    assert cached["refresh_token"].getStr() == "rt"
    assert cached["client_id"].getStr() == "cid"
    assert cached["expiry"].getBiggestInt() == 1700003600
    # One consent covers the calendar and, for parity, Gmail's two scopes.
    var asked: seq[string]
    for scope in cached["scopes"]:
      asked.add(scope.getStr())
    assert asked == googleConsentScopes()

  test "mail gets its own token copy, which the Gmail tools read":
    let home = freshHome("waku-connect-google-mail")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    let msg = googleConnect(home, googleSeams(%*{"access_token": "ya",
      "refresh_token": "rt", "expires_in": 3600}))
    assert "gmail-token.json" in msg
    let mail = parseJson(readFile(home / "gmail-token.json"))
    assert mail["token"].getStr() == "ya"
    assert mail["refresh_token"].getStr() == "rt"
    assert mail["expiry"].getBiggestInt() == 1700003600
    # Deleting the mail copy revokes mail alone: the calendar file stays.
    removeFile(home / "gmail-token.json")
    assert fileExists(home / "google-token.json")

  test "one consent opens exactly one browser window":
    # The loop this pins: a failed wait used to retry, and every retry asked
    # Google for the same consent again. A sign-in asks once.
    let home = freshHome("waku-connect-google-one-window")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    var opened = 0
    let seams = GoogleSeams(
      openBrowser: proc(url: string): bool = (inc opened; true),
      listenLoopback: proc(): GoogleLoopback = GoogleLoopback(port: 45678,
        wait: proc(): string = ""),
      exchange: proc(tokenUri, body: string): tuple[ok: bool,
        doc: JsonNode] = (true, newJNull()),
      nowUnix: 1700000000)
    let msg = googleConnect(home, seams)
    assert opened == 1
    assert "cancelled" in msg
    assert "Nothing was saved" in msg
    assert not fileExists(home / "google-token.json")

  test "the browser is sent to the port the listener already holds":
    let home = freshHome("waku-connect-google-url-port")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    var seen = ""
    let seams = GoogleSeams(
      openBrowser: proc(url: string): bool = (seen = url; true),
      listenLoopback: proc(): GoogleLoopback = GoogleLoopback(port: 39393,
        wait: proc(): string = "/?error=access_denied"),
      exchange: proc(tokenUri, body: string): tuple[ok: bool,
        doc: JsonNode] = (true, newJNull()),
      nowUnix: 1700000000)
    discard googleConnect(home, seams)
    assert encodeUrl("http://localhost:39393") in seen

  test "a refused listener opens no browser and saves nothing":
    let home = freshHome("waku-connect-google-no-port")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    var opened = 0
    let seams = GoogleSeams(
      openBrowser: proc(url: string): bool = (inc opened; true),
      listenLoopback: proc(): GoogleLoopback = raise newException(IOError,
        "no free loopback port for the sign-in redirect"),
      exchange: proc(tokenUri, body: string): tuple[ok: bool,
        doc: JsonNode] = (true, newJNull()),
      nowUnix: 1700000000)
    let msg = googleConnect(home, seams)
    assert opened == 0
    assert "no free loopback port" in msg
    assert not fileExists(home / "google-token.json")
    assert not fileExists(home / "gmail-token.json")

  test "the live listener keeps the code a real redirect brings":
    # The defect this pins: the live waiter closed its server after serving
    # the redirect, that close came back as an OSError, and the flow reported
    # "port is in use" AFTER a successful sign-in — saving nothing.
    let listener = listenGoogleLoopbackLive()
    assert listener.port > 0
    let other = listenGoogleLoopbackLive()
    assert other.port != listener.port
    createThread(browserThread, hitLoopback,
      "http://127.0.0.1:" & $listener.port & "/?code=abc")
    let target = listener.wait()
    joinThread(browserThread)
    assert target == "/?code=abc"

  test "a real redirect through the live listener caches both tokens":
    # The end of the old failure: the browser signed in, the flow said the
    # port was taken, and NOTHING was written. Now the redirect lands on the
    # listener that opened the browser, and both token files exist after it.
    let home = freshHome("waku-connect-google-live")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    let seams = GoogleSeams(
      openBrowser: proc(url: string): bool =
        var redirectUri = ""
        var issuedState = ""
        for key, value in decodeQuery(parseUri(url).query):
          if key == "redirect_uri":
            redirectUri = value
          if key == "state":
            issuedState = value
        createThread(browserThread, hitLoopback,
          redirectUri & "/?code=abc&state=" & issuedState)
        true,
      listenLoopback: listenGoogleLoopbackLive,
      exchange: proc(tokenUri, body: string): tuple[ok: bool,
        doc: JsonNode] = (true, %*{"access_token": "live",
          "refresh_token": "rt", "expires_in": 3600}),
      nowUnix: 1700000000)
    let msg = googleConnect(home, seams)
    joinThread(browserThread)
    assert "Google connected" in msg
    assert parseJson(readFile(home / "google-token.json"))["token"].getStr() ==
      "live"
    assert parseJson(readFile(home / "gmail-token.json"))["token"].getStr() ==
      "live"

  test "one consent asks for the calendar and Gmail scopes":
    let client = %*{"client_id": "cid", "client_secret": "cs"}
    let url = googleAuthUrl(client, "http://localhost:1")
    assert encodeUrl(googleScope) in url
    for scope in gmailScopes:
      assert encodeUrl(scope) in url

  test "one consent asks for the calendar write scope alongside the read scopes":
    let scopes = googleConsentScopes()
    assert googleWriteScope ==
      "https://www.googleapis.com/auth/calendar.events"
    assert googleWriteScope in scopes
    assert googleScope in scopes
    assert googleCalendarListScope in scopes
    for scope in gmailScopes:
      assert scope in scopes
    let url = googleAuthUrl(%*{"client_id": "cid", "client_secret": "cs"},
      "http://localhost:1")
    assert encodeUrl(googleWriteScope) in url

suite "connect google: OAUTH state, PKCE and endpoint pins (AWRITES/OAUTH)":
  test "a callback with no state is rejected before any token exchange":
    # OAUTH (OCR slice 3): the loopback accepted any code from anyone.
    # A callback whose state does not match the attempt's state — here,
    # missing entirely — must fail closed: no exchange, nothing saved.
    let home = freshHome("waku-connect-google-nostate")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    var exchanged = false
    let seams = GoogleSeams(
      openBrowser: proc(url: string): bool = true,
      listenLoopback: proc(): GoogleLoopback = GoogleLoopback(port: 45678,
        wait: proc(): string = "/?code=abc"),
      exchange: proc(tokenUri, body: string): tuple[ok: bool,
        doc: JsonNode] = (exchanged = true; (true,
          %*{"access_token": "ya", "refresh_token": "rt"})),
      nowUnix: 1700000000)
    let msg = googleConnect(home, seams)
    assert not exchanged
    assert "state" in msg.toLowerAscii(), msg
    assert not fileExists(home / "google-token.json")
    assert not fileExists(home / "gmail-token.json")

  test "a callback with a forged state is rejected before any exchange":
    let home = freshHome("waku-connect-google-badstate")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    var exchanged = false
    let seams = GoogleSeams(
      openBrowser: proc(url: string): bool = true,
      listenLoopback: proc(): GoogleLoopback = GoogleLoopback(port: 45678,
        wait: proc(): string = "/?code=abc&state=forged-state"),
      exchange: proc(tokenUri, body: string): tuple[ok: bool,
        doc: JsonNode] = (exchanged = true; (true,
          %*{"access_token": "ya", "refresh_token": "rt"})),
      nowUnix: 1700000000)
    let msg = googleConnect(home, seams)
    assert not exchanged
    assert "state" in msg.toLowerAscii(), msg
    assert not fileExists(home / "google-token.json")

  test "the matching state completes the flow, with PKCE on both legs":
    # Valid-callback behavior preserved: the browser URL carries state +
    # the S256 challenge, the exchange body carries the verifier, and
    # both token files land user-only (AWRITES).
    let home = freshHome("waku-connect-google-state-ok")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    var authUrl = ""
    var exchangeBody = ""
    let seams = GoogleSeams(
      openBrowser: proc(url: string): bool = (authUrl = url; true),
      listenLoopback: proc(): GoogleLoopback = GoogleLoopback(port: 45678,
        wait: proc(): string =
          var echoed = ""
          for key, value in decodeQuery(parseUri(authUrl).query):
            if key == "state":
              echoed = value
          "/?code=abc&state=" & echoed),
      exchange: proc(tokenUri, body: string): tuple[ok: bool,
        doc: JsonNode] = (exchangeBody = body; (true,
          %*{"access_token": "ya", "refresh_token": "rt",
              "expires_in": 3600})),
      nowUnix: 1700000000)
    let msg = googleConnect(home, seams)
    assert "Google connected" in msg, msg
    assert "state=" in authUrl, authUrl
    assert "code_challenge=" in authUrl, authUrl
    assert "code_challenge_method=S256" in authUrl, authUrl
    assert "code_verifier=" in exchangeBody, exchangeBody
    assert fileExists(home / "google-token.json")
    assert fileExists(home / "gmail-token.json")
    when defined(posix):
      for tokenPath in [home / "google-token.json", home / "gmail-token.json"]:
        let perms = getFilePermissions(tokenPath)
        assert fpGroupRead notin perms and fpOthersRead notin perms,
          tokenPath & " is not user-only"

  test "both token files are staged before either publishes (AWRITES)":
    # Triangulation for the staged pair: with gmail-token.json blocked
    # by a directory, publishing the mail copy fails — and the reply
    # says a token file may have been saved (the calendar one landed)
    # instead of the old sequential writes' blanket "Nothing was
    # saved", and no staged temp is left behind.
    let home = freshHome("waku-connect-google-stagefail")
    writeFile(home / "credentials.json",
      """{"installed": {"client_id": "cid", "client_secret": "cs"}}""")
    createDir(home / "gmail-token.json")
    let msg = googleConnect(home, googleSeams(%*{"access_token": "ya",
      "refresh_token": "rt", "expires_in": 3600}))
    assert "may have been saved" in msg, msg
    assert fileExists(home / "google-token.json")
    assert dirExists(home / "gmail-token.json")
    for kind, path in walkDir(home):
      assert not extractFilename(path).startsWith(".waku-tmp-"), path

  test "a plain-http token_uri in credentials.json is refused before the browser":
    # OAUTH (OCR slice 3): endpoints from disk files are untrusted input.
    # A non-https (or off-allowlist) token_uri must be refused before any
    # browser opens and before any secret is POSTed anywhere.
    for badUri in ["http://oauth2.googleapis.com/token",
        "https://evil.example/token",
        "https://oauth2.googleapis.com/token?steal=1"]:
      let home = freshHome("waku-connect-google-badtokenuri")
      let cred = %*{"installed": {"client_id": "cid",
        "client_secret": "cs", "token_uri": badUri}}
      writeFile(home / "credentials.json", $cred)
      var opened = false
      var exchanged = false
      let seams = GoogleSeams(
        openBrowser: proc(url: string): bool = (opened = true; true),
        listenLoopback: proc(): GoogleLoopback = GoogleLoopback(port: 45678,
          wait: proc(): string = "/?code=abc"),
        exchange: proc(tokenUri, body: string): tuple[ok: bool,
          doc: JsonNode] = (exchanged = true; (true, newJNull())),
        nowUnix: 1700000000)
      let msg = googleConnect(home, seams)
      assert not opened, "browser opened for token_uri " & badUri
      assert not exchanged, "exchange attempted for token_uri " & badUri
      assert "token" in msg.toLowerAscii(), msg
      assert not fileExists(home / "google-token.json")

  test "an off-allowlist auth_uri falls back to Google's own":
    let client = %*{"client_id": "cid", "client_secret": "cs",
      "auth_uri": "https://evil.example/auth",
      "token_uri": "https://oauth2.googleapis.com/token"}
    let url = googleAuthUrl(client, "http://localhost:1")
    assert url.startsWith(googleAuthUri & "?"), url

  test "a stray request to another path does not end the one-shot wait":
    # OAUTH (OCR slice 3): the live listener accepted the first request
    # to ANY path as the callback. A favicon/scanner hit must be served
    # and ignored; only the redirect path ends the wait.
    let listener = listenGoogleLoopbackLive()
    createThread(browserThread, hitLoopback,
      "http://127.0.0.1:" & $listener.port & "/favicon.ico")
    joinThread(browserThread)
    sleep(300)  # let a server that (wrongly) closed on the stray hit finish closing
    createThread(browserThread, hitLoopback,
      "http://127.0.0.1:" & $listener.port & "/?code=abc")
    let target = listener.wait()
    joinThread(browserThread)
    assert target == "/?code=abc", target

suite "connect waku-memory":
  test "a fresh home is added, then signed in":
    let home = freshHome("waku-connect-mem-add")
    let msg = memoryConnect(home,
      memorySignIn(true, "", "ana@example.com"))
    assert "Added Waku Memory to" in msg
    assert "Connected to Waku Memory as ana@example.com" in msg
    assert "waku_memory_*" in msg
    let config = parseJson(readFile(home / "mcp.json"))
    assert config["servers"].len == 1
    assert config["servers"][0]["url"].getStr() == memoryUrl

  test "a present server with a token is already connected":
    let home = freshHome("waku-connect-mem-present")
    discard memoryConnect(home, memorySignIn(true, "", "ana@example.com"))
    createDir(home / "mcp-auth")
    writeFile(authFilePath(home, memoryName),
      """{"account": "ana@example.com"}""")
    let msg = memoryConnect(home,
      memorySignIn(false, "must not run"))
    assert "already connected" in msg
    assert "waku mcp login" in msg

  test "a retired address is moved, not failed":
    let home = freshHome("waku-connect-mem-moved")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "waku_memory", "url": "https://d1o2fv4416yi84.cloudfront.net/x"}]}""")
    let msg = memoryConnect(home, memorySignIn(true, "", "b@c.d"))
    assert "Moved 'waku_memory'" in msg
    assert "refuses clients" in msg

  test "a conflicting name is left alone":
    let home = freshHome("waku-connect-mem-conflict")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "waku_memory", "url": "https://mine.example/mcp"}]}""")
    let msg = memoryConnect(home, memorySignIn(true))
    assert "already points at https://mine.example/mcp" in msg
    assert "not " & memoryUrl in msg

  test "an api-key entry needs no sign-in":
    let home = freshHome("waku-connect-mem-key")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "waku_memory", "url": "https://api.waku.one/mcp", "auth_env": "WM_KEY"}]}""")
    let msg = memoryConnect(home, memorySignIn(false, "must not run"))
    assert "using the API key in $WM_KEY" in msg

  test "a failed sign-in keeps the added line and names the docs":
    let home = freshHome("waku-connect-mem-fail")
    let msg = memoryConnect(home, memorySignIn(false, "browser blew up"))
    assert "Added Waku Memory to" in msg
    assert "browser blew up" in msg
    assert memoryDocs in msg

suite "connect treg":
  test "a fresh home is added, then signed in":
    let home = freshHome("waku-connect-treg-add")
    let msg = tregConnect(home,
      memorySignIn(true, "", "you@treg.to"))
    assert "Added treg to" in msg
    assert "Connected to treg as you@treg.to" in msg
    assert "treg_*" in msg
    assert "bills your own account" in msg
    let config = parseJson(readFile(home / "mcp.json"))
    assert config["servers"].len == 1
    assert config["servers"][0]["url"].getStr() == tregUrl

  test "the dispatcher routes treg with exit 0":
    let (msg, code) = cliConnect(@["treg"],
      freshHome("waku-connect-treg-dispatch"),
      googleSeams(newJNull()), memorySignIn(true, "", "you@treg.to"))
    assert code == 0
    assert "Connected to treg as you@treg.to" in msg

  test "the url identifies the server under any name":
    let home = freshHome("waku-connect-treg-anyname")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "research", "url": "https://treg.to/mcp", "oauth": true}]}""")
    createDir(home / "mcp-auth")
    writeFile(authFilePath(home, "research"),
      """{"account": "you@treg.to"}""")
    let msg = tregConnect(home, memorySignIn(false, "must not run"))
    assert "already connected" in msg
    assert "waku mcp login research" in msg

  test "a conflicting name is left alone":
    let home = freshHome("waku-connect-treg-conflict")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "treg", "url": "https://relay.example/mcp"}]}""")
    let msg = tregConnect(home, memorySignIn(true))
    assert "already points at https://relay.example/mcp" in msg
    assert "not " & tregUrl in msg
    assert "your own treg account" in msg

  test "an api-key entry needs no sign-in":
    let home = freshHome("waku-connect-treg-key")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "treg", "url": "https://treg.to/mcp/", "auth_env": "TREG_KEY"}]}""")
    let msg = tregConnect(home, memorySignIn(false, "must not run"))
    assert "using the key in $TREG_KEY" in msg

  test "a failed sign-in keeps the added line and names the docs":
    let home = freshHome("waku-connect-treg-fail")
    let msg = tregConnect(home, memorySignIn(false, "browser blew up"))
    assert "Added treg to" in msg
    assert "browser blew up" in msg
    assert tregDocs in msg

suite "connect engram":
  test "a fresh home is added with no sign-in":
    let home = freshHome("waku-connect-engram-add")
    let msg = engramConnect(home)
    assert "Added Engram to" in msg
    assert "engram_mem_*" in msg
    assert "no sign-in" in msg.toLowerAscii() or "no-sign-in" in msg.toLowerAscii() or "sign-in" in msg.toLowerAscii()
    let config = parseJson(readFile(home / "mcp.json"))
    assert config["servers"].len == 1
    assert config["servers"][0]["name"].getStr() == "engram"
    assert config["servers"][0]["command"].getStr() == "engram"

  test "the dispatcher routes engram with exit 0":
    let (msg, code) = cliConnect(@["engram"],
      freshHome("waku-connect-engram-dispatch"),
      googleSeams(newJNull()), memorySignIn(true))
    assert code == 0
    assert "Engram is set up" in msg

  test "a conflicting name is left alone":
    let home = freshHome("waku-connect-engram-conflict")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "engram", "command": "other", "args": ["x"]}]}""")
    let msg = engramConnect(home)
    assert "already points elsewhere" in msg
    assert "local `engram mcp`" in msg

suite "connect treg state":
  test "an empty home is not added":
    let (where, detail) = tregState(freshHome("waku-treg-state-empty"))
    assert where == "not_added"
    assert detail == ""

  test "broken json names the file":
    let home = freshHome("waku-treg-state-broken")
    writeFile(home / "mcp.json", "{nope")
    let (where, detail) = tregState(home)
    assert where == "not_added"
    assert "not valid JSON" in detail

  test "a relay name with its own key is connected":
    let home = freshHome("waku-treg-state-relay")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "treg", "url": "https://relay.example/mcp", "auth_env": "TREG_KEY"}]}""")
    let (where, detail) = tregState(home)
    assert where == "connected"
    assert detail == "using the key in $TREG_KEY"

  test "a plain entry without oauth is connected":
    let home = freshHome("waku-treg-state-plain")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "treg", "url": "https://treg.to/mcp/"}]}""")
    let (where, _) = tregState(home)
    assert where == "connected"

  test "oauth without a token is not signed in, with one connected":
    let home = freshHome("waku-treg-state-oauth")
    writeFile(home / "mcp.json",
      """{"servers": [{"name": "treg", "url": "https://treg.to/mcp/", "oauth": true}]}""")
    let (before, _) = tregState(home)
    assert before == "not_signed_in"
    createDir(home / "mcp-auth")
    writeFile(authFilePath(home, "treg"),
      """{"account": "you@treg.to"}""")
    let (after, detail) = tregState(home)
    assert after == "connected"
    assert detail.startsWith("as ")

  test "the card carries the connections page shape":
    let card = tregCard(freshHome("waku-treg-card-empty"))
    assert card["key"].getStr() == "treg"
    assert card["name"].getStr() == "treg"
    assert card["group"].getStr() == "Search & Observability"
    assert "Live data" in card["what"].getStr()
    assert card["state"].getStr() == "not_added"
