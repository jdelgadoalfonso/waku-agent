## NETBOUNDS client adoption II (OCR follow-ups slice B, T2/F2b):
## the six further `newTlsHttpClient` sites outside the original
## slice-B surfaces — `waku.nim` skill-install fetch, `arena_live`
## Jev POST, `dashboard/live` catalog fetch, `pgvector` embeddings,
## `google_auth` live fetch (token refresh, credential-bearing),
## `langmem` embeddings — adopted onto `http.nim`'s bounded factory
## (`cappedFetch`, plus the redirect-following `cappedFetchFollow`
## variant for the two credential-free GETs whose benign traffic
## legitimately redirects — see the suite comments).
##
## RED-first pins, same idioms as `test_netbounds_clients.nim`:
## loopback stubs recording hits; a `gopher://` base (dialed as
## plain HTTP by std/httpclient) must be refused BEFORE any dial,
## oversize bodies abort at the cap, clients close on error paths.
##
## Redirect verdicts this suite pins: the two GET fetches with no
## or optional credentials (skill install — user-typed URL, Python
## `urlopen` parity; catalog — provider models endpoint) FOLLOW
## redirects (max 5) with per-hop scheme validation and stdlib's
## cross-origin Authorization/Cookie stripping. The four
## credential-bearing POSTs to fixed API bases are single-hop.

import std/[json, net, os, strutils, unittest]

import ../src/arena_live
import ../src/dashboard/live
import ../src/google_auth
import ../src/langmem
import ../src/pgvector
import ../src/waku

# ── loopback stubs that record hits ───────────────────────────────────

const
  nbPort = 18154
  plainPort = 18155

type NbCfg = object
  port: int
  hitFile: string
  plain: bool

proc recordHit(cfg: NbCfg, line: string) =
  if cfg.hitFile.len == 0:
    return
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
      except OSError:
        client.close()
        continue
      if reqLine.len > 0:
        recordHit(cfg, reqLine & " auth=" & auth)
      var body = ""
      while body.len < contentLen:
        let chunk = client.recv(contentLen - body.len)
        if chunk.len == 0:
          break
        body.add(chunk)
      proc redirect(location: string) =
        client.send("HTTP/1.1 302 Found\r\nLocation: " & location &
          "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      if not cfg.plain and reqLine.contains("/redir-gopher"):
        redirect("gopher://127.0.0.1:" & $nbPort & "/secret-target")
      elif not cfg.plain and reqLine.contains("/redir-cross"):
        redirect("http://127.0.0.1:" & $plainPort & "/landing")
      elif not cfg.plain and reqLine.contains("/redir-abs"):
        redirect("http://127.0.0.1:" & $nbPort & "/final")
      elif not cfg.plain and reqLine.contains("/redir-root"):
        redirect("/final")
      elif not cfg.plain and reqLine.contains("/redir-rel"):
        redirect("final")
      elif not cfg.plain and reqLine.contains("/big"):
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n")
        let chunk = repeat("x", 100_000)
        var sent = 0
        while sent < 6_000_000:
          client.send(chunk)
          sent += chunk.len
          sleep(15)
      elif not cfg.plain and reqLine.contains("/cut"):
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n" & repeat("z", 1000))
      elif not cfg.plain and reqLine.contains("/conflict"):
        client.send("HTTP/1.1 409 Conflict\r\nContent-Length: 2\r\n" &
          "Connection: close\r\n\r\n{}")
      else:
        body = """{"ok":true,"data":[{"embedding":[0.1,0.25]}]}"""
        client.send("HTTP/1.1 200 OK\r\nContent-Type: application/json" &
          "\r\nContent-Length: " & $body.len &
          "\r\nConnection: close\r\n\r\n" & body)
    except OSError:
      discard
    try: client.close()
    except OSError: discard

var nbThread: Thread[NbCfg]
var plainThread: Thread[NbCfg]
var nbStarted = false
var nbHitFile = ""
var plainHitFile = ""

proc warm(port: int) =
  for _ in 0 ..< 100:
    try:
      var s = newSocket()
      s.connect("127.0.0.1", Port(port))
      s.close()
      break
    except OSError:
      sleep(50)

proc ensureNb() =
  if not nbStarted:
    nbStarted = true
    let pid = $getCurrentProcessId()
    nbHitFile = getTempDir() / ("waku-b2-hits-" & pid & ".log")
    plainHitFile = getTempDir() / ("waku-b2-plain-" & pid & ".log")
    for f in [nbHitFile, plainHitFile]:
      if fileExists(f):
        removeFile(f)
    createThread(nbThread, serveNb,
      NbCfg(port: nbPort, hitFile: nbHitFile))
    createThread(plainThread, serveNb,
      NbCfg(port: plainPort, hitFile: plainHitFile, plain: true))
    warm(nbPort)
    warm(plainPort)

proc hitText(): string =
  ensureNb()
  if fileExists(nbHitFile): readFile(nbHitFile) else: ""

proc plainHitText(): string =
  ensureNb()
  if fileExists(plainHitFile): readFile(plainHitFile) else: ""

proc clearHits() =
  ensureNb()
  for f in [nbHitFile, plainHitFile]:
    if fileExists(f):
      removeFile(f)

proc nbUrl(path: string): string =
  "http://127.0.0.1:" & $nbPort & path

proc gopherUrl(path: string): string =
  "gopher://127.0.0.1:" & $nbPort & path

# ── (a) scheme before credentials ─────────────────────────────────────

suite "scheme before credentials (adoption II)":
  test "skill-install fetch refuses a non-http scheme before any dial":
    ensureNb()
    clearHits()
    var msg = ""
    try:
      discard fetchHttp(gopherUrl("/SKILL.md"))
    except CatchableError as e:
      msg = e.msg
    assert hitText() == "",
      "the gopher request was dialed: " & hitText()
    assert "http" in msg.toLowerAscii(),
      "refusal must name the scheme rule, got: " & msg

  test "skill-install fetch refuses a redirect to a non-http scheme":
    ensureNb()
    clearHits()
    var msg = ""
    try:
      discard fetchHttp(nbUrl("/redir-gopher"))
    except CatchableError as e:
      msg = e.msg
    assert "secret-target" notin hitText(),
      "the redirect target was dialed: " & hitText()
    assert "http" in msg.toLowerAscii(),
      "refusal must name the scheme rule, got: " & msg

  test "catalog fetch refuses a non-http scheme before the key dials":
    ensureNb()
    clearHits()
    var msg = ""
    try:
      discard liveCatalogFetch(gopherUrl("/models"), "KEYSECRET")
    except CatchableError as e:
      msg = e.msg
    assert hitText() == "",
      "the key-bearing request was dialed: " & hitText()
    assert "http" in msg.toLowerAscii(),
      "refusal must name the scheme rule, got: " & msg

  test "jev post refuses a non-http endpoint before the key dials":
    ensureNb()
    clearHits()
    let (ok, text, _) = liveJevPostAt(gopherUrl("/systemone"), "{}",
      "JEVSECRET")
    assert hitText() == "",
      "the key-bearing request was dialed: " & hitText()
    check not ok
    assert "http" in text.toLowerAscii(),
      "refusal must name the scheme rule, got: " & text

  test "google fetch refuses a non-http URL before bearer/secret dial":
    ensureNb()
    clearHits()
    let (status, text) = liveGoogleFetch(gopherUrl("/token"), "POST",
      "client_secret=GOOGLESECRET", "BEARERSECRET")
    assert hitText() == "",
      "the credential-bearing request was dialed: " & hitText()
    check status == 0
    assert "http" in text.toLowerAscii(),
      "refusal must name the scheme rule, got: " & text

  test "pgvector embed refuses a non-http base before the key dials":
    ensureNb()
    clearHits()
    let c = newPgClient("postgres://u:p@h/db", "PGSECRET",
      openaiBase = "gopher://127.0.0.1:" & $nbPort)
    let ans: EmbedAnswer = c.embed("hello")
    assert hitText() == "",
      "the key-bearing request was dialed: " & hitText()
    check not ans.ok
    assert "http" in ans.detail.toLowerAscii(),
      "detail must name the scheme rule, got: " & ans.detail

  test "langmem embed refuses a non-http base before the key dials":
    ensureNb()
    clearHits()
    let c = newLangMemClient("LMSECRET",
      openaiBase = "gopher://127.0.0.1:" & $nbPort)
    let ans: EmbedBatch = c.embedTexts(@["hello"])
    assert hitText() == "",
      "the key-bearing request was dialed: " & hitText()
    check not ans.ok
    assert "http" in ans.detail.toLowerAscii(),
      "detail must name the scheme rule, got: " & ans.detail

# ── (b) oversize bodies abort at the cap ──────────────────────────────

suite "oversize bodies (adoption II)":
  test "skill-install fetch refuses an oversize body at the cap":
    ensureNb()
    var msg = ""
    try:
      discard fetchHttp(nbUrl("/big"))
    except CatchableError as e:
      msg = e.msg
    assert "cap" in msg.toLowerAscii() or "exceed" in msg.toLowerAscii(),
      "oversize body was not refused at a cap, got: " &
      msg[0 ..< min(120, msg.len)]

  test "catalog fetch refuses an oversize body at the cap":
    ensureNb()
    var msg = ""
    try:
      discard liveCatalogFetch(nbUrl("/big"), "")
    except CatchableError as e:
      msg = e.msg
    assert "cap" in msg.toLowerAscii() or "exceed" in msg.toLowerAscii(),
      "oversize body was not refused at a cap, got: " &
      msg[0 ..< min(120, msg.len)]

  test "jev post answers not-ok on an oversize body":
    ensureNb()
    let (ok, text, _) = liveJevPostAt(nbUrl("/big"), "{}", "k")
    check not ok
    assert "cap" in text.toLowerAscii() or "exceed" in text.toLowerAscii(),
      "oversize body was not refused at a cap, got: " &
      text[0 ..< min(120, text.len)]

  test "google fetch answers status 0 on an oversize body":
    ensureNb()
    let (status, text) = liveGoogleFetch(nbUrl("/big"), "GET", "", "")
    check status == 0
    assert "cap" in text.toLowerAscii() or "exceed" in text.toLowerAscii(),
      "oversize body was not refused at a cap, got: " &
      text[0 ..< min(120, text.len)]

  test "pgvector embed answers not-ok naming the cap on oversize":
    ensureNb()
    let c = newPgClient("postgres://u:p@h/db", "k",
      openaiBase = nbUrl("/big"))
    let ans: EmbedAnswer = c.embed("hello")
    check not ans.ok
    assert "cap" in ans.detail.toLowerAscii() or
      "exceed" in ans.detail.toLowerAscii(),
      "oversize body was not refused at a cap, got: " & ans.detail

  test "langmem embed answers not-ok naming the cap on oversize":
    ensureNb()
    let c = newLangMemClient("k", openaiBase = nbUrl("/big"))
    let ans: EmbedBatch = c.embedTexts(@["hello"])
    check not ans.ok
    assert "cap" in ans.detail.toLowerAscii() or
      "exceed" in ans.detail.toLowerAscii(),
      "oversize body was not refused at a cap, got: " & ans.detail

# ── redirects: followed where benign, validated per hop ───────────────

suite "redirect handling (adoption II)":
  test "skill-install fetch follows absolute, root and relative redirects":
    ensureNb()
    for path in ["/redir-abs", "/redir-root", "/redir-rel"]:
      let body = fetchHttp(nbUrl(path))
      check "0.25" in body

  test "skill-install fetch relays a 409 as HttpRequestError":
    ensureNb()
    var msg = ""
    try:
      discard fetchHttp(nbUrl("/conflict"))
    except CatchableError as e:
      msg = e.msg
    assert "409" in msg, "4xx relay must carry the status line: " & msg

  test "catalog fetch strips Authorization on a cross-origin redirect":
    ensureNb()
    clearHits()
    let body = liveCatalogFetch(nbUrl("/redir-cross"), "KEYSECRET")
    check "0.25" in body
    assert "KEYSECRET" notin plainHitText(),
      "the key rode the cross-origin hop: " & plainHitText()
    assert "KEYSECRET" in hitText(),
      "the key rode the first (same-origin) hop: " & hitText()

# ── (c) clients close on error paths ──────────────────────────────────

suite "clients close on error paths (adoption II)":
  test "no fd leak across mid-body failures (fetchHttp + google)":
    ensureNb()
    proc fdCount(): int =
      result = 0
      for _ in walkDir("/proc/self/fd"):
        inc result
    discard fetchHttp(nbUrl("/final"))
    let before = fdCount()
    for _ in 0 ..< 12:
      var raised = false
      try:
        discard fetchHttp(nbUrl("/cut"))
      except CatchableError:
        raised = true
      check raised
      let (status, _) = liveGoogleFetch(nbUrl("/cut"), "GET", "", "")
      check status == 0
    let after = fdCount()
    assert after <= before + 2,
      "fds leaked on error paths: before=" & $before & " after=" & $after

# ── benign behaviour preserved ────────────────────────────────────────

suite "benign behaviour preserved (adoption II)":
  test "fetchHttp and catalog fetch return the stub body":
    ensureNb()
    check "0.25" in fetchHttp(nbUrl("/final"))
    check "0.25" in liveCatalogFetch(nbUrl("/models"), "k")

  test "jev post, google fetch answer on the stub":
    ensureNb()
    let (ok, text, _) = liveJevPostAt(nbUrl("/systemone"), "{}", "k")
    check ok and "0.25" in text
    let (status, body) = liveGoogleFetch(nbUrl("/token"), "POST",
      "grant_type=refresh_token", "")
    check status == 200 and "0.25" in body

  test "pgvector and langmem embeds parse the stub vector":
    ensureNb()
    let pc = newPgClient("postgres://u:p@h/db", "k",
      openaiBase = nbUrl(""))
    let pa: EmbedAnswer = pc.embed("hello")
    check pa.ok and pa.vec.len == 2
    let lc = newLangMemClient("k", openaiBase = nbUrl(""))
    let la: EmbedBatch = lc.embedTexts(@["hello"])
    check la.ok and la.vecs.len == 1 and la.vecs[0].len == 2
