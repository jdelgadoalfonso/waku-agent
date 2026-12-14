## NETBOUNDS client adoption (OCR follow-ups slice B, T2): the
## slice-8 bounded HTTP factory (`http.nim`: `requireHttpScheme`
## before any credential header/client, `cappedFetch` streaming
## abort-at-cap with timeout + defer-close) adopted in the remaining
## direct `newTlsHttpClient` users slice 8 inventoried but did not
## adopt: discord, telegram, mcp (post+get), mem0, zep, connect
## (Google token exchange), otel (span POST) and graph/hostfns
## (plugin fetch).
##
## RED-first pins (written before the fix, against the live seams):
##  - (a) credential headers / credential-bearing bodies are never
##    sent before scheme validation: a `gopher://` base URL (which
##    std/httpclient dials as plain HTTP) is refused before any dial.
##    Pre-fix the loopback stub RECORDS the hit, credentials and all.
##  - (b) oversize response bodies abort at the cap while streaming,
##    never buffered whole and truncated after the fact.
##  - (c) clients close on error paths incl. mid-body failure
##    (fd-flat proof, the slice-8 idiom).
## Benign behaviour (status/body/session-header contracts) is pinned
## alongside so the migration cannot quietly change it.
##
## Offline: stub servers are loopback threads recording hits to a
## file, exactly as `test_netbounds_confine.nim` does.

import std/[json, net, os, strutils, times, unittest]

import ../src/connect
import ../src/discord
import ../src/graph/hostfns
import ../src/loop
import ../src/mcp
import ../src/mem0
import ../src/otel
import ../src/telegram
import ../src/tools
import ../src/wire
import ../src/zep

# ── loopback stub that records hits ───────────────────────────────────

const
  nbPort = 18151
  plainPort = 18152
  otelPort = 18153
    ## Otel gets its own stub thread: its `/v1/traces` route sleeps
    ## mid-body, and a single-threaded stub would queue the next
    ## bodyslow test behind it (the slice-8 stub never noticed
    ## because its bodyslow pin ran last).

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
      var tokenHdr = ""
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
            elif name == "x-api-key":
              tokenHdr = parts[1].strip()
      except OSError:
        client.close()
        continue
      # The warmup probe connects and closes without a request line;
      # it is not a hit (and recording it races `clearHits`).
      if reqLine.len > 0:
        recordHit(cfg, reqLine & " auth=" & auth & " apikey=" & tokenHdr)
      var body = ""
      while body.len < contentLen:
        let chunk = client.recv(contentLen - body.len)
        if chunk.len == 0:
          break
        body.add(chunk)
      if not cfg.plain and reqLine.contains("/bigjson"):
        # A >cap body that is still valid token JSON: a buffering
        # client parses it whole and reports success; a capped one
        # refuses at the cap.
        let bigBody = "{\"access_token\":\"tok\",\"pad\":\"" &
          repeat("x", 6_000_000) & "\"}"
        client.send("HTTP/1.1 200 OK\r\nContent-Type: application/json" &
          "\r\nContent-Length: " & $bigBody.len &
          "\r\nConnection: close\r\n\r\n")
        var sent = 0
        while sent < bigBody.len:
          let n = min(100_000, bigBody.len - sent)
          client.send(bigBody[sent ..< sent + n])
          sent += n
          sleep(10)
      elif not cfg.plain and reqLine.contains("/big"):
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n")
        let chunk = repeat("x", 100_000)
        var sent = 0
        while sent < 6_000_000:
          client.send(chunk)
          sent += chunk.len
          sleep(15)
      elif not cfg.plain and reqLine.contains("/v1/traces"):
        # Otel's fixed path: headers, a dribble, a long pause. A
        # status-only reader answers now; a buffering one waits.
        client.send("HTTP/1.1 202 Accepted\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n")
        client.send(repeat("y", 1000))
        sleep(2500)
        client.send(repeat("y", 1000))
      elif not cfg.plain and reqLine.contains("/bodyslow"):
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n")
        client.send(repeat("y", 1000))
        sleep(2500)
        client.send(repeat("y", 1000))
      elif not cfg.plain and reqLine.contains("/cut"):
        client.send("HTTP/1.1 200 OK\r\nContent-Length: 6000000\r\n" &
          "Connection: close\r\n\r\n" & repeat("z", 1000))
        # close with the promised body missing: mid-body failure
      elif not cfg.plain and reqLine.contains("/conflict"):
        let b = "{}"
        client.send("HTTP/1.1 409 Conflict\r\nContent-Length: 2\r\n" &
          "Connection: close\r\n\r\n" & b)
      else:
        body = """{"ok":true,"access_token":"tok","result":[]}"""
        client.send("HTTP/1.1 200 OK\r\nContent-Type: application/json" &
          "\r\nMcp-Session-Id: sess-1" &
          "\r\nContent-Length: " & $body.len &
          "\r\nConnection: close\r\n\r\n" & body)
    except OSError:
      discard
    try: client.close()
    except OSError: discard

var nbThread: Thread[NbCfg]
var plainThread: Thread[NbCfg]
var otelThread: Thread[NbCfg]
var nbStarted = false
var nbHitFile = ""

proc warm(port: int) =
  for _ in 0 ..< 100:
    try:
      var s = newSocket()
      s.connect("127.0.0.1", Port(port))
      s.close()
      break
    except OSError:
      sleep(50)

proc ensureNb(): string =
  if not nbStarted:
    nbStarted = true
    nbHitFile = getTempDir() / ("waku-b-hits-" &
      $getCurrentProcessId() & ".log")
    if fileExists(nbHitFile):
      removeFile(nbHitFile)
    createThread(nbThread, serveNb,
      NbCfg(port: nbPort, hitFile: nbHitFile))
    createThread(plainThread, serveNb,
      NbCfg(port: plainPort, hitFile: "", plain: true))
    createThread(otelThread, serveNb,
      NbCfg(port: otelPort, hitFile: ""))
    warm(nbPort)
    warm(plainPort)
    warm(otelPort)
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

proc gopherUrl(path: string): string =
  "gopher://127.0.0.1:" & $nbPort & path

# ── hostfns fetch harness (the test_hostfns.nim shape) ────────────────

proc hostfnsFetch(req: JsonNode, hitsBefore: string): JsonNode =
  discard hitsBefore
  var events: seq[JsonNode] = @[]
  let notify: Observer = proc(kind: string, ev: JsonNode) {.closure.} =
    if kind == "tool":
      events.add(ev)
  var reg: ToolRegistry
  reg.register(Tool(name: "noop", description: "stub",
    inputSchema: %*{"type": "object"},
    fn: proc(args: JsonNode): string {.closure.} = "ok"))
  let dead = LlmClient(
    create: proc(r: JsonNode): JsonNode {.closure.} =
      raise newException(CatchableError, "no llm here"),
    stream: nil)
  let scope = newHostScope(dead, reg, "m")
  installHostScope(scope)
  let table = hostFns(scope)
  let handle = nextHostHandle()
  beginHostCall(handle, %*{"message": "x"}, @["fetch"], notify)
  result = parseJson($table.fetch(handle, $req))
  endHostCall(handle)

# ── (a) scheme before credentials ─────────────────────────────────────

suite "scheme before credentials":
  test "discord refuses a non-http scheme before the Bot token dials":
    discard ensureNb()
    clearHits()
    var msg = ""
    try:
      discard liveDiscordPost(gopherUrl("/channels/1/messages"), "{}",
        "BOTSECRET")
    except CatchableError as e:
      msg = e.msg
    assert hitText() == "",
      "the credential-bearing request was dialed: " & hitText()
    assert "http" in msg.toLowerAscii(),
      "refusal must name the scheme rule, got: " & msg

  test "telegram refuses a non-http scheme before the path token dials":
    discard ensureNb()
    clearHits()
    var msg = ""
    try:
      discard liveTelegramHttp(
        gopherUrl("/botTGSECRET/getUpdates"), "")
    except CatchableError as e:
      msg = e.msg
    assert hitText() == "",
      "the token-bearing request was dialed: " & hitText()
    assert "http" in msg.toLowerAscii(),
      "refusal must name the scheme rule, got: " & msg

  test "mcp post+get refuse a non-http scheme before the bearer dials":
    discard ensureNb()
    clearHits()
    var msgPost = ""
    try:
      discard liveHttpPost(gopherUrl("/rpc"), "{}", "", "BEARERSECRET")
    except CatchableError as e:
      msgPost = e.msg
    assert hitText() == "",
      "the bearer-bearing POST was dialed: " & hitText()
    assert "http" in msgPost.toLowerAscii(),
      "refusal must name the scheme rule, got: " & msgPost
    var msgGet = ""
    try:
      discard liveHttpGet(gopherUrl("/meta"), "BEARERSECRET")
    except CatchableError as e:
      msgGet = e.msg
    assert hitText() == "",
      "the bearer-bearing GET was dialed: " & hitText()
    assert "http" in msgGet.toLowerAscii(),
      "refusal must name the scheme rule, got: " & msgGet

  test "mem0 refuses a non-http host before the API key dials":
    discard ensureNb()
    clearHits()
    let c = newMem0Client("MEM0SECRET", "u1",
      host = "gopher://127.0.0.1:" & $nbPort)
    let r: Mem0Result = c.search("q")
    assert hitText() == "",
      "the key-bearing request was dialed: " & hitText()
    check not r.ok
    assert "http" in r.detail.toLowerAscii(),
      "detail must name the scheme rule, got: " & r.detail

  test "zep refuses a non-http host before the API key dials":
    discard ensureNb()
    clearHits()
    let c = newZepClient("ZEPSECRET", "u1",
      host = "gopher://127.0.0.1:" & $nbPort)
    let r: ZepResult = c.search("q")
    assert hitText() == "",
      "the key-bearing request was dialed: " & hitText()
    check not r.ok
    assert "http" in r.detail.toLowerAscii(),
      "detail must name the scheme rule, got: " & r.detail

  test "connect refuses a non-http token URI before the secret dials":
    discard ensureNb()
    clearHits()
    let (ok, doc) = exchangeGoogleLive(gopherUrl("/token"),
      "code=x&client_secret=GOOGLESECRET")
    assert hitText() == "",
      "the secret-bearing exchange was dialed: " & hitText()
    check not ok
    check doc.kind == JNull

  test "hostfns fetch refuses a non-http URL before plugin headers dial":
    discard ensureNb()
    clearHits()
    let ans = hostfnsFetch(%*{"url": gopherUrl("/x"), "method": "GET",
      "headers": {"Authorization": "Bearer PLUGINSECRET"}}, "")
    assert hitText() == "",
      "the header-bearing fetch was dialed: " & hitText()
    check ans["ok"].getBool() == false
    assert "http" in ans["error"].getStr().toLowerAscii(),
      "refusal must name the scheme rule, got: " & ans["error"].getStr()

  test "otel's endpoint parser already refuses a non-http scheme":
    # Preserved pin (passes pre- and post-adoption): parseOtlpEndpoint
    # is the scheme gate otel always had; adoption adds cap/timeout/
    # close underneath it, it does not move the gate.
    check newSpanExporter("gopher://127.0.0.1:4317").isNil

# ── (b) oversize bodies abort at the cap ──────────────────────────────

suite "oversize bodies":
  test "telegram refuses an oversize body at the cap":
    discard ensureNb()
    var msg = ""
    try:
      discard liveTelegramHttp(nbUrl("/big"), "{}")
    except CatchableError as e:
      msg = e.msg
    assert "cap" in msg.toLowerAscii() or "exceed" in msg.toLowerAscii(),
      "oversize telegram body was not refused at a cap, got: " &
      msg[0 ..< min(120, msg.len)]

  test "mcp post refuses an oversize body at the cap":
    discard ensureNb()
    var msg = ""
    try:
      discard liveHttpPost(nbUrl("/big"), "{}", "", "")
    except CatchableError as e:
      msg = e.msg
    assert "cap" in msg.toLowerAscii() or "exceed" in msg.toLowerAscii(),
      "oversize mcp body was not refused at a cap, got: " &
      msg[0 ..< min(120, msg.len)]

  test "mem0 answers ok=false on an oversize body":
    discard ensureNb()
    # search posts to <host>/v3/memories/search/ — point the host at
    # the /big route by using a client whose host carries the path.
    let c2 = newMem0Client("k", "u1", host = nbUrl("/big"))
    let r2: Mem0Result = c2.search("q")
    check not r2.ok
    assert "cap" in r2.detail.toLowerAscii() or
      "exceed" in r2.detail.toLowerAscii(),
      "oversize mem0 body was not refused at a cap, got: " & r2.detail

  test "zep answers ok=false on an oversize body":
    discard ensureNb()
    let c = newZepClient("k", "u1", host = nbUrl("/big"))
    let r: ZepResult = c.search("q")
    check not r.ok
    assert "cap" in r.detail.toLowerAscii() or
      "exceed" in r.detail.toLowerAscii(),
      "oversize zep body was not refused at a cap, got: " & r.detail

  test "connect refuses an oversize token body at the cap":
    discard ensureNb()
    let (ok, _) = exchangeGoogleLive(nbUrl("/bigjson"),
      "code=x&client_secret=s")
    check not ok

  test "hostfns fetch errors on an oversize body":
    discard ensureNb()
    let ans = hostfnsFetch(%*{"url": nbUrl("/big"), "method": "GET"}, "")
    check ans["ok"].getBool() == false
    assert "cap" in ans["error"].getStr().toLowerAscii() or
      "exceed" in ans["error"].getStr().toLowerAscii(),
      "oversize plugin fetch was not refused at a cap, got: " &
      ans["error"].getStr()

  test "discord answers on headers without reading the body":
    discard ensureNb()
    let t0 = epochTime()
    let code = liveDiscordPost(nbUrl("/bodyslow"), "{}", "tok")
    let elapsed = epochTime() - t0
    check code == 200
    assert elapsed < 1.5,
      "discord post waited for a body it discards (" & $elapsed & "s)"

  test "otel answers on headers without reading the body":
    discard ensureNb()
    let exp = newSpanExporter("127.0.0.1:" & $otelPort)
    check not exp.isNil
    exp.turn("hi")
    let t0 = epochTime()
    let res = exp.flush()
    let elapsed = epochTime() - t0
    check res.ok
    assert elapsed < 1.5,
      "otel post waited for a body it discards (" & $elapsed & "s)"

# ── (c) clients close on error paths ──────────────────────────────────

suite "clients close on error paths":
  test "no fd leak across mid-body failures (mcp + telegram)":
    discard ensureNb()
    proc fdCount(): int =
      result = 0
      for _ in walkDir("/proc/self/fd"):
        inc result
    discard liveTelegramHttp(nbUrl("/x"), "")
    let before = fdCount()
    for _ in 0 ..< 12:
      var raisedPost = false
      try:
        discard liveHttpPost(nbUrl("/cut"), "{}", "", "")
      except CatchableError:
        raisedPost = true
      check raisedPost
      var raisedTg = false
      try:
        discard liveTelegramHttp(nbUrl("/cut"), "{}")
      except CatchableError:
        raisedTg = true
      check raisedTg
    let after = fdCount()
    assert after <= before + 2,
      "fds leaked on error paths: before=" & $before & " after=" & $after

# ── benign behaviour preserved ────────────────────────────────────────

suite "benign behaviour preserved":
  test "discord post returns the stub status":
    discard ensureNb()
    check liveDiscordPost(nbUrl("/channels/1/messages"), "{}", "tok") == 200

  test "telegram GET returns the body, and a 409 raises its status line":
    discard ensureNb()
    let body = liveTelegramHttp(nbUrl("/getUpdates"), "")
    check "access_token" in body
    var msg = ""
    try:
      discard liveTelegramHttp(nbUrl("/conflict"), "{}")
    except CatchableError as e:
      msg = e.msg
    assert "409" in msg,
      "the 4xx relay must carry the status line, got: " & msg
    check telegramFault(msg) == pfConflict

  test "mcp post returns status, body and the session header":
    discard ensureNb()
    let r = liveHttpPost(nbUrl("/rpc"), "{}", "", "")
    check r.status == 200
    check "access_token" in r.body
    check r.sessionId == "sess-1"
    let (code, text) = liveHttpGet(nbUrl("/meta"), "")
    check code == 200
    check "access_token" in text

  test "mem0 and zep search answer ok on the stub":
    discard ensureNb()
    let mc = newMem0Client("k", "u1", host = nbUrl(""))
    let mr: Mem0Result = mc.search("q")
    check mr.ok and mr.status == 200
    let zc = newZepClient("k", "u1", host = nbUrl(""))
    let zr: ZepResult = zc.search("q")
    check zr.ok and zr.status == 200

  test "connect exchange parses the stub token document":
    discard ensureNb()
    let (ok, doc) = exchangeGoogleLive(nbUrl("/token"), "code=x")
    check ok
    check doc.jget("access_token").getStr() == "tok"

  test "hostfns fetch returns status, headers and body":
    discard ensureNb()
    let ans = hostfnsFetch(%*{"url": nbUrl("/x"), "method": "GET"}, "")
    check ans["ok"].getBool() == true
    check ans["value"]["status"].getInt() == 200
    check "access_token" in ans["value"]["body"].getStr()

  test "otel flush answers ok on the plain stub":
    discard ensureNb()
    let exp = newSpanExporter("127.0.0.1:" & $plainPort)
    check not exp.isNil
    exp.turn("hi")
    check exp.flush().ok
