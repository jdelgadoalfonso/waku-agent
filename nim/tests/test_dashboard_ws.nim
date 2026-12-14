## Dashboard WebSocket push (`/api/ws`) — server loop pins.
##
## The push channel shares `defaultServe`'s socket loop: loopback
## only, driven synchronously by calling `serveOne` on an accepted
## client and `wsTick` with an injected clock, so no thread and no
## wall time decide the outcome. Pins: the upgrade registers the
## client and answers 101 with the RFC digest; trace events push
## incrementally per client cursor (first tick only syncs, like
## `/api/events` without a cursor); a client ping is answered pong;
## dirty ticks fire on cadence; a closed or silent client is
## reaped; a mismatched Origin is refused 403; a plain GET without
## upgrade headers is the ordinary 404. `allowWs=false` remains the
## refusal posture for a caller whose loop never ticks, pinned below
## as the explicit flag; both shipped loops pass true — the rig's
## multiplex pass is pinned in test_supervisor_hookup.nim.

import std/[json, nativesockets, net, os, strutils, tables, tempfiles,
  unittest]
import ../src/dashboard
import ../src/ws

proc freePort(): int =
  var probe = newSocket()
  probe.bindAddr(Port(0), "127.0.0.1")
  result = int(probe.getLocalAddr()[1])
  probe.close()

proc wsTestServer(root: string): (DashboardServer, Socket, int) =
  var deps: DashboardDeps
  deps.home = root
  deps.today = "2026-12-10"
  deps.env = initTable[string, string]()
  let port = freePort()
  var srv = DashboardServer(host: "127.0.0.1", port: port, deps: deps)
  (srv, bindDashboardListener(srv), port)

proc connectClient(port: int, request: string): Socket =
  result = newSocket()
  result.connect("127.0.0.1", Port(port))
  result.send(request)

proc acceptOne(listener: Socket): Socket =
  listener.accept(result)

proc upgradeRequest(port: int, origin = ""): string =
  "GET /api/ws HTTP/1.1\r\n" &
    "Host: 127.0.0.1:" & $port & "\r\n" &
    "Upgrade: websocket\r\n" &
    "Connection: Upgrade\r\n" &
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" &
    "Sec-WebSocket-Version: 13\r\n" &
    (if origin.len > 0: "Origin: " & origin & "\r\n" else: "") &
    "\r\n"

proc readReplyHead(client: Socket): string =
  ## The status line + headers of the handshake (or refusal) reply.
  while true:
    let line = client.recvLine()
    result.add(line & "\n")
    if line.strip().len == 0:
      break

proc noDataWithin(client: Socket, timeoutMs: int): bool =
  ## True when nothing arrives within the window. The poll-recv
  ## with a var buffer is the A2A reader's pattern (a plain
  ## `recv(size)` waits to fill `size`, and `selectRead` proved
  ## unreliable on data sockets in this sandbox).
  var chunk = ""
  try:
    discard client.recv(chunk, 1, timeoutMs)
    result = chunk.len == 0
  except TimeoutError:
    result = true

proc readWsFrame(client: Socket): WsFrame =
  ## One server frame off the loopback socket, waiting briefly for
  ## the bytes the tick just sent.
  var buffer = ""
  var timeouts = 0
  while timeouts < 50:
    let size = wsFrameSize(buffer)
    if size >= 0 and buffer.len >= size:
      return decodeWsFrame(buffer)
    var chunk = ""
    try:
      discard client.recv(chunk, 1, 100)
      buffer.add(chunk)
    except TimeoutError:
      inc timeouts
  doAssert false, "no complete frame arrived"
  decodeWsFrame(buffer)

proc appendTrace(root, line: string) =
  let dir = root / "traces"
  createDir(dir)
  writeFile(dir / "2026-12-10.jsonl",
    (if fileExists(dir / "2026-12-10.jsonl"):
      readFile(dir / "2026-12-10.jsonl") else: "") & line & "\n")

suite "wsUpgradeKey validation":
  proc headers(pairs: varargs[(string, string)]): Table[string, string] =
    result = initTable[string, string]()
    for (k, v) in pairs:
      result[k] = v

  test "a well-formed upgrade yields its key":
    check wsUpgradeKey(headers(
      ("upgrade", "websocket"), ("connection", "keep-alive, Upgrade"),
      ("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
      ("host", "127.0.0.1:7777"),
      ("origin", "http://127.0.0.1:7777"))) ==
      "dGhlIHNhbXBsZSBub25jZQ=="

  test "no key, no upgrade":
    check wsUpgradeKey(headers(
      ("upgrade", "websocket"), ("connection", "Upgrade"),
      ("host", "127.0.0.1:7777"))) == ""

  test "no upgrade token in Connection":
    check wsUpgradeKey(headers(
      ("upgrade", "websocket"), ("connection", "keep-alive"),
      ("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
      ("host", "127.0.0.1:7777"))) == ""

  test "a cross-origin browser is refused":
    check wsUpgradeKey(headers(
      ("upgrade", "websocket"), ("connection", "Upgrade"),
      ("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
      ("host", "127.0.0.1:7777"),
      ("origin", "http://evil.example:7777"))) == ""

  test "a non-browser client without Origin is allowed":
    check wsUpgradeKey(headers(
      ("upgrade", "websocket"), ("connection", "Upgrade"),
      ("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
      ("host", "127.0.0.1:7777"))) == "dGhlIHNhbXBsZSBub25jZQ=="

suite "dashboard ws push over loopback":
  test "handshake, incremental events, ping/pong, dirty, reap on close":
    let root = createTempDir("waku-dashws-", "")
    var (srv, listener, port) = wsTestServer(root)
    appendTrace(root, """{"kind":"turn","n":1}""")
    let client = connectClient(port,
      upgradeRequest(port, "http://127.0.0.1:" & $port))
    let t0 = nowMonoMs()
    check serveOne(srv, acceptOne(listener), allowWs = true)
    check srv.wsClients.len == 1
    let head = readReplyHead(client)
    check head.startsWith("HTTP/1.1 101 Switching Protocols")
    check "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" in head

    # First tick only syncs the cursor (line 1 is history, not news):
    # a sync frame names the position, then silence until real news.
    wsTick(srv, t0 + 300)
    check srv.wsClients[0].cursor == 1
    let sync = parseJson(readWsFrame(client).payload)
    check sync["type"].getStr() == "sync"
    check sync["cursor"].getInt() == 1
    check noDataWithin(client, 50)

    appendTrace(root, """{"kind":"turn","n":2}""")
    wsTick(srv, t0 + 600)
    let frame = readWsFrame(client)
    check frame.opcode == wsOpText
    let pushed = parseJson(frame.payload)
    check pushed["type"].getStr() == "events"
    check pushed["events"][0]["n"].getInt() == 2
    check pushed["cursor"].getInt() == 2

    # A masked client ping is answered with an echoing pong.
    client.send(encodeWsFrame(wsOpPing, "hi", "\x01\x02\x03\x04"))
    wsTick(srv, t0 + 900)
    let pong = readWsFrame(client)
    check pong.opcode == wsOpPong
    check pong.payload == "hi"

    # The dirty cadence fires the /api/data refetch tick.
    wsTick(srv, t0 + 5_300)
    let dirty = parseJson(readWsFrame(client).payload)
    check dirty["type"].getStr() == "dirty"

    client.close()
    wsTick(srv, t0 + 5_600)
    check srv.wsClients.len == 0
    listener.close()
    removeDir(root)

  test "a silent client is reaped after the pong window":
    let root = createTempDir("waku-dashws-", "")
    var (srv, listener, port) = wsTestServer(root)
    let client = connectClient(port, upgradeRequest(port))
    let t0 = nowMonoMs()
    check serveOne(srv, acceptOne(listener), allowWs = true)
    discard readReplyHead(client)
    wsTick(srv, t0 + 95_000)
    check srv.wsClients.len == 0
    listener.close()
    removeDir(root)

  test "an oversize frame header reaps the client; an incomplete one waits":
    # RED pre-fix: wsDrainClient treated -2 like -1 ("keep waiting"), so
    # an oversize announcement buffered in c.buffer instead of reaping
    # the client. An incomplete header (-1) must still wait normally.
    let root = createTempDir("waku-dashws-", "")
    var (srv, listener, port) = wsTestServer(root)
    let client = connectClient(port, upgradeRequest(port))
    let t0 = nowMonoMs()
    check serveOne(srv, acceptOne(listener), allowWs = true)
    discard readReplyHead(client)
    client.send("\x81")                # one byte of a frame header: -1
    wsTick(srv, t0 + 300)
    check srv.wsClients.len == 1
    discard readWsFrame(client)        # the first tick's sync frame
    # Complete the header masked, 127-form, declaring 2_000_000 bytes:
    # wsFrameSize says -2 the moment the length is whole.
    client.send("\xff\x00\x00\x00\x00\x00\x1e\x84\x80\x01\x02\x03\x04")
    wsTick(srv, t0 + 600)
    check srv.wsClients.len == 0
    check noDataWithin(client, 200)    # the server dropped the socket
    listener.close()
    removeDir(root)

  test "a cross-origin upgrade is refused 403 and registers nothing":
    let root = createTempDir("waku-dashws-", "")
    var (srv, listener, port) = wsTestServer(root)
    let client = connectClient(port,
      upgradeRequest(port, "http://evil.example"))
    check not serveOne(srv, acceptOne(listener), allowWs = true)
    check srv.wsClients.len == 0
    check readReplyHead(client).startsWith("HTTP/1.1 403 Forbidden")
    listener.close()
    removeDir(root)

  test "an explicit allowWs=false refuses upgrades and registers nothing":
    let root = createTempDir("waku-dashws-", "")
    var (srv, listener, port) = wsTestServer(root)
    let client = connectClient(port, upgradeRequest(port))
    check not serveOne(srv, acceptOne(listener), allowWs = false)
    check srv.wsClients.len == 0
    check readReplyHead(client).startsWith("HTTP/1.1 403 Forbidden")
    listener.close()
    removeDir(root)

  test "a plain GET without upgrade headers is the ordinary 404":
    let root = createTempDir("waku-dashws-", "")
    var (srv, listener, port) = wsTestServer(root)
    let client = connectClient(port,
      "GET /api/ws HTTP/1.1\r\nHost: 127.0.0.1:" & $port & "\r\n\r\n")
    check not serveOne(srv, acceptOne(listener), allowWs = true)
    check srv.wsClients.len == 0
    check readReplyHead(client).startsWith("HTTP/1.1 404")
    listener.close()
    removeDir(root)
