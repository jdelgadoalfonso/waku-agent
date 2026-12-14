## NETBOUNDS + CONFINE (OCR slice 8, T11): credentials before scheme,
## unbounded bodies, DNS fail-open/TOCTOU, fabricated status, Secure
## cookies over http, octal IPv4, oversize ws/whatsapp frames, and
## lexical-only path confinement with git honouring repo config.
##
## RED-first pins (written before the fix, against the seams that
## existed): each test below fails on the pre-fix tree for the reason
## its comment names. Offline: stub servers are loopback threads that
## record hits to a file; the only subprocess is a real `git` in a
## temp repo (the CONFINE git pin needs git itself to prove the
## repo config cannot execute).

import std/[httpclient, json, net, os, osproc, strutils, times, unittest]

import ../src/gitlab
import ../src/http
import ../src/run_command
import ../src/search
import ../src/tools
import ../src/whatsapp
import ../src/ws

# ── loopback stub that records hits ───────────────────────────────────

const nbPort = 18141

type NbCfg = object
  port: int
  hitFile: string

proc recordHit(cfg: NbCfg, line: string) =
  try:
    var f = open(cfg.hitFile, fmAppend)
    f.writeLine(line)
    f.close()
  except IOError:
    discard

proc serveNb(cfg: NbCfg) {.thread.} =
  var server = newSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(cfg.port), "127.0.0.1")
  server.listen()
  while true:
    var client: Socket
    accept(server, client)
    try:
      var reqLine = ""
      var auth = ""
      var token = ""
      var contentLen = 0
      try:
        reqLine = client.recvLine()
        while true:
          let line = client.recvLine()
          if line.strip().len == 0:
            break
          let parts = line.split(":", 1)
          if parts.len == 2:
            let name = parts[0].strip().toLowerAscii()
            if name == "content-length":
              try: contentLen = parseInt(parts[1].strip())
              except ValueError: discard
            elif name == "authorization":
              auth = parts[1].strip()
            elif name == "private-token":
              token = parts[1].strip()
      except OSError:
        client.close()
        continue
      recordHit(cfg, reqLine & " auth=" & auth & " token=" & token)
      var body = ""
      while body.len < contentLen:
        let chunk = client.recv(contentLen - body.len)
        if chunk.len == 0:
          break
        body.add(chunk)
      if reqLine.contains("/big"):
        # Content-Length far beyond any cap, then slow chunks forever:
        # a streaming reader aborts at its cap; a buffering one waits.
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n")
        let chunk = repeat("x", 100_000)
        var sent = 0
        while sent < 6_000_000:
          client.send(chunk)
          sent += chunk.len
          sleep(30)
      elif reqLine.contains("/bodyslow"):
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n")
        client.send(repeat("y", 1000))
        sleep(2500)
        client.send(repeat("y", 1000))
      elif reqLine.contains("/cut"):
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n" & repeat("z", 1000))
        # close with the promised body missing: mid-body failure
      elif reqLine.contains("/slow"):
        sleep(2500)
        body = "{}"
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n" &
          "Connection: close\r\n\r\n{}")
      else:
        body = """{"choices":[{"message":{"content":"hi"}}]}"""
        client.send("HTTP/1.1 200 OK\r\nContent-Type: application/json" &
          "\r\nContent-Length: " & $body.len &
          "\r\nConnection: close\r\n\r\n" & body)
    except OSError:
      discard
    try: client.close()
    except OSError: discard

var nbThread: Thread[NbCfg]
var nbStarted = false
var nbHitFile = ""

proc ensureNb(): string =
  if not nbStarted:
    nbStarted = true
    nbHitFile = getTempDir() / ("waku-nb-hits-" &
      $getCurrentProcessId() & ".log")
    if fileExists(nbHitFile):
      removeFile(nbHitFile)
    createThread(nbThread, serveNb, NbCfg(port: nbPort, hitFile: nbHitFile))
    for _ in 0 ..< 100:
      try:
        var s = newSocket()
        s.connect("127.0.0.1", Port(nbPort))
        s.close()
        break
      except OSError:
        sleep(50)
  result = nbHitFile

proc hitText(): string =
  let f = ensureNb()
  if fileExists(f): readFile(f) else: ""

proc clearHits() =
  let f = ensureNb()
  if fileExists(f):
    removeFile(f)

proc nbUrl(path: string): string =
  "http://127.0.0.1:" & $nbPort & path

proc tmpDirNb(name: string): string =
  result = getTempDir() / ("waku-nb-" & name & "-" &
    $getCurrentProcessId())
  if dirExists(result):
    removeDir(result)
  createDir(result)

# ── search: octal, fetch_url literal SSRF, fabricated status ─────────

suite "search netbounds":
  test "octal 4-part IPv4 fails closed (0177.0.0.1 is loopback)":
    # RED pre-fix: the 4-part branch parseInt-decimals 0177 to 177 and
    # returns false, escaping the leading-zero check below it.
    check navBlockedUrl("http://0177.0.0.1/")
    check navBlockedUrl("http://0177.0.0.01/")
    check not navBlockedUrl("http://177.0.0.1/")

  test "fetch_url refuses a private literal without fetching":
    var called = false
    let fetch: SearchFetchFn =
      proc(url, meth, body, agent: string): tuple[ok: bool,
          text: string] =
        called = true
        (true, "secret page")
    let text = fetchUrl(fetch, "http://127.0.0.1/admin")
    check not called
    check "refuse" in text.toLowerAscii() or
      "will not open" in text.toLowerAscii()

  test "adaptSearchFetch never fabricates a 200":
    # RED pre-fix: the adapter reports status 200 for any wrapped
    # fetch, so browseInSession cannot see the real status or any
    # redirect the wrapped fetch already followed.
    let inner: SearchFetchFn =
      proc(url, meth, body, agent: string): tuple[ok: bool,
          text: string] =
        (true, "wrapped body")
    let adapted = adaptSearchFetch(inner)
    let res = adapted("https://example.com/", "GET", "", "", "")
    check not (res.ok and res.status == 200)

suite "search secure cookies":
  test "a Secure cookie is not sent over http after a downgrade":
    # RED pre-fix: the jar keeps only name=value, so a cookie set by
    # the https origin rides the http redirect hop in plaintext.
    let home = tmpDirNb("secure-home")
    var cookieAtHttp = "unset"
    var cookieAtHttps = "unset"
    let fetch: BrowseFetchFn =
      proc(url, meth, body, agent, cookie: string): tuple[ok: bool,
          text: string, setCookies: seq[string], status: int,
          location: string] {.closure.} =
        if url == "https://a.example/start":
          return (true, "", @["sid=abc; Secure; Path=/"], 302,
            "http://a.example/next")
        if url == "http://a.example/next":
          cookieAtHttp = cookie
          return (true, "", @["plain=1; Path=/"], 302,
            "https://a.example/final")
        cookieAtHttps = cookie
        return (true, "<p>done</p>", @[], 200, "")
    let text = browseInSession(fetch, home, "s1", "https://a.example/start",
      "GET", "", 20, 1000)
    check "done" in text
    assert cookieAtHttp == "",
      "Secure cookie leaked over http: " & cookieAtHttp
    assert cookieAtHttps == "plain=1; sid=abc",
      "both cookies ride https (Secure included): " & cookieAtHttps
    removeDir(home)

  test "a legacy untagged jar entry never rides http but rides https":
    # RED pre-fix: a jar persisted before the Secure tag existed holds
    # bare name=value — sessionCookieHeader sent it over http like any
    # plain cookie, so a pre-tag Secure cookie leaked on the downgrade.
    # No retroactive marking is safe, so untagged entries are https-only.
    let home = tmpDirNb("legacy-home")
    createDir(home / "browse_sessions")
    writeFile(home / "browse_sessions" / "s1.json",
      """{"id":"s1","created":1000,"updated":1000,""" &
      """"lastUrl":"https://a.example/start","history":[],""" &
      """"cookies":{"a.example|sid":"legacy-secret"}} """ & "\n")
    var cookieAtHttp = "unset"
    var cookieAtHttps = "unset"
    let fetch: BrowseFetchFn =
      proc(url, meth, body, agent, cookie: string): tuple[ok: bool,
          text: string, setCookies: seq[string], status: int,
          location: string] {.closure.} =
        if url == "https://a.example/start":
          cookieAtHttps = cookie
          return (true, "", @[], 302, "http://a.example/next")
        cookieAtHttp = cookie
        return (true, "<p>done</p>", @[], 200, "")
    let text = browseInSession(fetch, home, "s1", "https://a.example/start",
      "GET", "", 20, 1000)
    check "done" in text
    assert cookieAtHttps == "sid=legacy-secret",
      "legacy cookie must still ride https: " & cookieAtHttps
    assert cookieAtHttp == "",
      "legacy untagged cookie leaked over http: " & cookieAtHttp
    removeDir(home)

  test "freshly tagged cookies keep both-scheme behaviour":
    # Triangulation: the legacy fail-closed must not withhold cookies
    # set (and tagged) by current code — Secure stays https-only and a
    # plain cookie set without Secure rides http exactly as before,
    # including after a save/load round trip through the jar file.
    let home = tmpDirNb("tagged-home")
    let setter: BrowseFetchFn =
      proc(url, meth, body, agent, cookie: string): tuple[ok: bool,
          text: string, setCookies: seq[string], status: int,
          location: string] {.closure.} =
        (true, "<p>set</p>", @["sid=abc; Secure; Path=/",
          "plain=1; Path=/"], 200, "")
    discard browseInSession(setter, home, "s1", "https://a.example/start",
      "GET", "", 20, 1000)
    var cookieAtHttp = "unset"
    var cookieAtHttps = "unset"
    let fetch: BrowseFetchFn =
      proc(url, meth, body, agent, cookie: string): tuple[ok: bool,
          text: string, setCookies: seq[string], status: int,
          location: string] {.closure.} =
        if url == "https://a.example/start":
          return (true, "", @[], 302, "http://a.example/next")
        if url == "http://a.example/next":
          cookieAtHttp = cookie
          return (true, "", @[], 302, "https://a.example/final")
        cookieAtHttps = cookie
        return (true, "<p>done</p>", @[], 200, "")
    discard browseInSession(fetch, home, "s1", "https://a.example/start",
      "GET", "", 20, 1001)
    assert cookieAtHttp == "plain=1",
      "plain cookie must keep riding http: " & cookieAtHttp
    assert cookieAtHttps == "plain=1; sid=abc",
      "both cookies must ride https: " & cookieAtHttps
    removeDir(home)

# ── ws / whatsapp bounds ──────────────────────────────────────────────

suite "ws frame bounds":
  test "an oversize frame is refused, not decoded":
    # RED pre-fix: wsFrameSize happily reports a multi-megabyte frame
    # and decodeWsFrame materialises it.
    let wire = encodeWsFrame(wsOpText, repeat("a", 2_000_000))
    check wsFrameSize(wire) == -2
    expect(ValueError):
      discard decodeWsFrame(wire)

suite "whatsapp request bounds":
  proc socketPairViaLoopback(): (Socket, Socket) =
    var listener = newSocket()
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(18142), "127.0.0.1")
    listener.listen()
    var client = newSocket()
    client.connect("127.0.0.1", Port(18142))
    var server: Socket
    listener.accept(server)
    listener.close()
    (client, server)

  test "an oversize request line is refused":
    discard ensureNb()  # warm the binary's socket paths the same way
    let (client, server) = socketPairViaLoopback()
    defer:
      client.close()
      server.close()
    client.send("POST /webhook" & repeat("x", 20_000) &
      " HTTP/1.1\r\nContent-Length: 0\r\n\r\n")
    expect(ValueError):
      discard readWhatsappRequest(server)

  test "an oversize Content-Length body is refused":
    let (client, server) = socketPairViaLoopback()
    defer:
      client.close()
      server.close()
    client.send("POST /webhook HTTP/1.1\r\n" &
      "X-Hub-Signature-256: sha256=x\r\n" &
      "Content-Length: 5000000\r\n\r\n")
    client.close()
    expect(ValueError):
      discard readWhatsappRequest(server)

# ── http: scheme before credentials ───────────────────────────────────

suite "http scheme before credentials":
  test "a non-http scheme with a credential is refused before any dial":
    # RED pre-fix: postJson builds the Authorization header and dials
    # the gopher:// URL; the stub records the hit (and the bearer).
    discard ensureNb()
    clearHits()
    let t = Transport(baseUrl: "gopher://127.0.0.1:" & $nbPort & "/v1",
      apiKey: "secret", wire: wkOpenAi)
    var msg = ""
    try:
      discard t.createRemote(%*{"model": "m", "system": "s",
        "messages": [{"role": "user", "content": "hi"}],
        "tools": [], "max_tokens": 16})
    except CatchableError as e:
      msg = e.msg
    assert hitText() == "",
      "the credential-bearing request was dialed: " & hitText()
    assert "http" in msg.toLowerAscii(),
      "refusal must name the scheme rule, got: " & msg

  test "gitlab live get refuses a non-http scheme before sending token":
    discard ensureNb()
    clearHits()
    let (ok, status, text) = liveGitlabGet(
      "gopher://127.0.0.1:" & $nbPort & "/api/v4/user", "tok123")
    assert hitText() == "",
      "the token-bearing request was dialed: " & hitText()
    check not ok and status == 0
    assert "http" in text.toLowerAscii()

# ── run_command CONFINE ───────────────────────────────────────────────

suite "run_command confine":
  test "a symlink escape is refused by isSafePath and by runRead":
    # RED pre-fix: isSafePath is lexical, so link/secret.txt (link ->
    # outside the workspace) passes, and runRead never checks args
    # against the workdir at all.
    let ws = tmpDirNb("ws-link")
    let outside = tmpDirNb("outside-link")
    writeFile(outside / "secret.txt", "s3cret\n")
    createSymlink(outside, ws / "link")
    let savedCwd = getCurrentDir()
    try:
      setCurrentDir(ws)
      assert not isSafePath("link/secret.txt"),
        "symlink escape passed isSafePath"
      check isSafePath("notes.txt")
    finally:
      setCurrentDir(savedCwd)
    var ran = false
    let run: RunRunner = proc(argv: seq[string], workdir: string,
        timeoutSec: int): ProcResult {.closure.} =
      ran = true
      ProcResult(timedOut: false, code: 0, stdout: "s3cret", stderr: "")
    let msg = runRead(run, ws, "cat", @["link/secret.txt"], ws, 20)
    check not ran
    check "refuse" in msg.toLowerAscii()
    check ws / "link" == ws / "link"  # silence unused warnings shape
    removeFile(ws / "link")
    removeDir(ws)
    removeDir(outside)

  test "git argv neutralises repo config before the subcommand":
    # RED pre-fix: argv is bare `git status`, so .git/config keys like
    # core.fsmonitor / diff.external / textconv drivers execute.
    let (okSt, argvSt, _) = runArgv("git", @["status"])
    check okSt
    let stText = argvSt.join(" ")
    assert "-c core.fsmonitor=false" in stText, stText
    assert "-c core.pager=cat" in stText, stText
    var posStatus = -1
    for i, a in argvSt:
      if a == "status":
        posStatus = i
        break
    assert posStatus > 0 and argvSt[posStatus - 1] != "git",
      "neutralisers must precede the subcommand: " & stText
    let (okDf, argvDf, _) = runArgv("git", @["diff"])
    check okDf
    assert "--no-ext-diff" in argvDf and "--no-textconv" in argvDf,
      argvDf.join(" ")

  proc gitIn(dir: string, args: seq[string]) =
    let p = startProcess("git", dir, args, options = {poUsePath})
    discard p.waitForExit()
    p.close()

  test "a seeded malicious .git/config cannot execute under run_command":
    # RED pre-fix: `git status` in this repo runs the fsmonitor
    # command from .git/config and the marker appears.
    let repo = tmpDirNb("git-evil")
    gitIn(repo, @["init", "-q"])
    writeFile(repo / "a.txt", "one\n")
    gitIn(repo, @["add", "a.txt"])
    gitIn(repo, @["-c", "user.email=a@b.c", "-c", "user.name=t",
      "commit", "-qm", "init"])
    let marker = repo / "PWNED"
    let evil = repo / "evil.sh"
    writeFile(evil, "#!/bin/sh\ntouch \"" & marker & "\"\n")
    discard execCmdEx("chmod +x \"" & evil & "\"")
    gitIn(repo, @["config", "core.fsmonitor", evil])
    gitIn(repo, @["config", "core.pager", evil])
    let msg = runRead(liveRunCommand, repo, "git", @["status"],
      repo, 20)
    assert not fileExists(marker),
      "repo config executed under run_command; output: " & msg
    # Triangulation: diff.external from the same crafted config must
    # not run either (--no-ext-diff), against an unstaged change.
    let markerExt = repo / "PWNED-ext"
    let evilExt = repo / "evil-ext.sh"
    writeFile(evilExt, "#!/bin/sh\ntouch \"" & markerExt & "\"\n")
    discard execCmdEx("chmod +x \"" & evilExt & "\"")
    gitIn(repo, @["config", "diff.external", evilExt])
    writeFile(repo / "a.txt", "one\ntwo\n")
    discard runRead(liveRunCommand, repo, "git", @["diff"], repo, 20)
    assert not fileExists(markerExt),
      "diff.external from repo config executed under run_command"
    removeDir(repo)

# ── capped streaming fetch (the http.nim seam post-fix introduces) ────

suite "http capped fetch":
  test "oversize body aborts while streaming at the cap":
    discard ensureNb()
    let t0 = epochTime()
    let r = cappedFetch(nbUrl("/big"), "GET", "", newHttpHeaders(),
      cap = 50_000, timeoutMs = 10_000)
    let elapsed = epochTime() - t0
    check r.truncated
    check r.text.len == 50_000
    check r.status == 200
    assert elapsed < 1.5,
      "fetch waited for the whole body (" & $elapsed & "s) instead of " &
      "aborting at the cap"

  test "timeout is honored against a slow server":
    discard ensureNb()
    let t0 = epochTime()
    var msg = ""
    try:
      discard cappedFetch(nbUrl("/slow"), "GET", "", newHttpHeaders(),
        cap = 50_000, timeoutMs = 300)
    except CatchableError as e:
      msg = e.msg
    let elapsed = epochTime() - t0
    check "timed out" in msg.toLowerAscii() or "timeout" in msg.toLowerAscii()
    assert elapsed < 1.5, "timeout took " & $elapsed & "s"

  test "a non-http scheme is refused before the client is built":
    var msg = ""
    try:
      discard cappedFetch("gopher://127.0.0.1:18141/x", "GET", "",
        newHttpHeaders(), cap = 1000, timeoutMs = 1000)
    except CatchableError as e:
      msg = e.msg
    check "http" in msg.toLowerAscii()

  test "clients close on mid-body failure (no fd leak)":
    discard ensureNb()
    proc fdCount(): int =
      result = 0
      for _ in walkDir("/proc/self/fd"):
        inc result
    discard cappedFetch(nbUrl("/big"), "GET", "", newHttpHeaders(),
      cap = 10_000, timeoutMs = 5000)
    let before = fdCount()
    for _ in 0 ..< 12:
      var raised = false
      try:
        discard cappedFetch(nbUrl("/cut"), "GET", "", newHttpHeaders(),
          cap = 1_000_000, timeoutMs = 5000)
      except CatchableError:
        raised = true
      check raised
    let after = fdCount()
    assert after <= before + 2,
      "fds leaked on error paths: before=" & $before & " after=" & $after

  test "llm non-streaming fetch caps the body instead of buffering it":
    discard ensureNb()
    let t = Transport(baseUrl: nbUrl("/big") & "/v1", apiKey: "k",
      wire: wkOpenAi)
    var msg = ""
    try:
      discard t.createRemote(%*{"model": "m", "system": "s",
        "messages": [{"role": "user", "content": "hi"}],
        "tools": [], "max_tokens": 16})
    except CatchableError as e:
      msg = e.msg
    assert "cap" in msg.toLowerAscii() or "exceed" in msg.toLowerAscii(),
      "oversize LLM body was not refused at a cap, got: " & msg[0 ..< min(120, msg.len)]

  test "gitlab live get truncates at its body cap while streaming":
    discard ensureNb()
    let (ok, status, text) = liveGitlabGet(nbUrl("/big"), "tok")
    check ok and status == 200
    check text.len == gitlabBodyCap

  test "whatsapp post answers on headers without reading the body":
    discard ensureNb()
    let t0 = epochTime()
    let code = liveWhatsappPost(nbUrl("/bodyslow"), "{}", "tok")
    let elapsed = epochTime() - t0
    check code == 200
    assert elapsed < 1.5,
      "whatsapp post waited for a body it discards (" & $elapsed & "s)"

# ── DNS: fail-closed, per-hop, pinned http dials ──────────────────────

suite "dns checked dial":
  proc publicResolver(host: string): seq[string] =
    @["93.184.216.34"]

  test "resolver failure and empty answers fail closed":
    let boom: DnsResolveFn =
      proc(host: string): seq[string] {.closure.} =
        raise newException(OSError, "nxdomain")
    check dnsBlockedBy(boom, "a.example")
    let empty: DnsResolveFn =
      proc(host: string): seq[string] {.closure.} = @[]
    check dnsBlockedBy(empty, "a.example")
    check not dnsBlockedBy(publicResolver, "a.example")
    let priv: DnsResolveFn =
      proc(host: string): seq[string] {.closure.} = @["10.0.0.9"]
    check dnsBlockedBy(priv, "a.example")

  test "a redirect hop resolving private is refused before dialing":
    let home = tmpDirNb("rebind-home")
    var hopCalls = 0
    let resolver: DnsResolveFn =
      proc(host: string): seq[string] {.closure.} =
        if host == "b.example": @["169.254.169.254"] else: @["93.184.216.34"]
    let hop: BrowseHopFn =
      proc(url, meth, body, agent, cookie, dialUrl,
          hostHeader: string): tuple[ok: bool, text: string,
          setCookies: seq[string], status: int, location: string] {.closure.} =
        inc hopCalls
        if url == "https://a.example/start":
          return (true, "", @[], 302, "https://b.example/meta")
        return (true, "<p>metadata</p>", @[], 200, "")
    let fetch: BrowseFetchFn =
      proc(url, meth, body, agent, cookie: string): tuple[ok: bool,
          text: string, setCookies: seq[string], status: int,
          location: string] {.closure.} =
        browseHopChecked(resolver, hop, url, meth, body, agent, cookie)
    let text = browseInSession(fetch, home, "s1",
      "https://a.example/start", "GET", "", 20, 1000)
    check hopCalls == 1
    check "metadata" notin text
    removeDir(home)

  test "http dials are pinned to the validated IP with the original Host":
    let (blocked, dialUrl, hostHeader) =
      checkedDialTarget(publicResolver, "http://a.example:8080/x?y=1")
    check not blocked
    check dialUrl == "http://93.184.216.34:8080/x?y=1"
    check hostHeader == "a.example:8080"
    # https cannot be pinned through std/httpclient without breaking
    # SNI/cert verification (the URL hostname is the SNI name), so the
    # seam keeps the hostname and relies on per-hop revalidation.
    let (blocked2, dialUrl2, hostHeader2) =
      checkedDialTarget(publicResolver, "https://a.example/x")
    check not blocked2
    check dialUrl2 == "https://a.example/x"
    check hostHeader2 == ""

  test "rebinding answers resolve once: the dial uses the checked set":
    var calls = 0
    let rebinding: DnsResolveFn =
      proc(host: string): seq[string] {.closure.} =
        inc calls
        if calls == 1: @["93.184.216.34"] else: @["127.0.0.1"]
    let (blocked, dialUrl, _) =
      checkedDialTarget(rebinding, "http://a.example/x")
    check not blocked
    check calls == 1
    check dialUrl == "http://93.184.216.34/x"
