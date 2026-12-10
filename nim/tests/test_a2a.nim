## T6 tests: the phase-2 A2A loopback surface. Offline by construction:
## `handleNext` is driven over a loopback client the test connects itself
## (connect, send, serve, read: one thread, no scheduler), and the one
## blocking client (`a2aExchange`) runs against a stub served by a helper
## thread, the dashboard/http test precedent. No external network.

import std/[json, monotimes, nativesockets, net, os, strutils, times,
  unittest]

import ../src/a2a
import ../src/delegation
import ../src/wire

proc httpRequest(meth, path, token, body: string): string =
  ## One raw HTTP/1.1 request: the test speaks the wire, not a client.
  result = meth & " " & path & " HTTP/1.1\r\nHost: 127.0.0.1\r\n"
  if token.len > 0:
    result.add("Authorization: Bearer " & token & "\r\n")
  if body.len > 0:
    result.add("Content-Type: application/json\r\nContent-Length: " &
      $body.len & "\r\n")
  result.add("Connection: close\r\n\r\n")
  result.add(body)

proc rawRequest(srv: A2aServer, token: string, card: JsonNode,
    turn: A2aTurnFn, lastTask: var JsonNode, request: string): string =
  ## Connect and send first, then let the single-threaded server answer,
  ## then read it all back: deterministic without a helper thread.
  let client = newSocket()
  defer: client.close()
  client.connect("127.0.0.1", Port(srv.port))
  client.send(request)
  discard handleNext(srv, token, card, turn, lastTask, 10000)
  while true:
    var chunk = ""
    try:
      chunk = client.recv(4096)
    except OSError:
      break
    if chunk.len == 0:
      break
    result.add(chunk)

proc stubTurn(task: JsonNode, emit: A2aEmit): JsonNode =
  let turnId = task.jget("turn_id").getStr()
  emit("event", %*{"type": "event", "payload": {"kind": "stub"}})
  let done = %*{"type": "done", "payload": {"reply": "ok", "turn_id": turnId}}
  emit("done", done)
  a2aTaskFromLines(turnId, @[done])

suite "a2a T6 loopback surface":
  test "card names the graph-builder and carries no secret":
    let card = graphBuilderCard("http://127.0.0.1:1234")
    check card["name"].getStr() == "graph-builder"
    check card["url"].getStr() == "http://127.0.0.1:1234"
    check card["capabilities"]["streaming"].getBool()
    check "WAKU_A2A_TOKEN" notin $card
    check "token" notin $card

  test "tokenEqual is content-blind and refuses empty":
    check tokenEqual("abc", "abc")
    check not tokenEqual("abc", "abd")
    check not tokenEqual("abc", "ab")
    check not tokenEqual("", "")
    check not tokenEqual("", "a")

  test "mintA2aToken is 64 hex chars and fresh":
    let first = mintA2aToken()
    let second = mintA2aToken()
    check first.len == 64
    check first != second
    for ch in first:
      check ch in {'0' .. '9', 'a' .. 'f'}

  test "reserveLoopbackPort hands a bindable port":
    let port = reserveLoopbackPort()
    check port > 0
    let srv = newA2aServer(port = port)
    check srv.port == port
    srv.listen.close()

  test "taskFromLines maps done to completed and error to failed":
    let done = %*{"type": "done", "payload": {"reply": "ok"}}
    let completed = a2aTaskFromLines("t1", @[done])
    check completed["status"]["state"].getStr() == "completed"
    check completed["artifacts"]["reply"].getStr() == "ok"
    let failed = a2aTaskFromLines("t1", @[%*{"type": "error",
      "payload": {"message": "nope"}}])
    check failed["status"]["state"].getStr() == "failed"
    let empty = a2aTaskFromLines("t1", @[])
    check empty["status"]["state"].getStr() == "failed"

  test "sse frame keeps kind first and the event fields over it":
    let frame = a2aSseFrame("done", %*{"type": "done",
      "payload": {"x": 1}})
    check frame.startsWith("data: ")
    check frame.endsWith("\n\n")
    let obj = parseJson(frame[6 .. ^3])
    check obj["kind"].getStr() == "done"
    check obj["type"].getStr() == "done"
    check obj["payload"]["x"].getInt() == 1

  test "card is public and the rpc endpoint needs the token":
    let srv = newA2aServer(port = 0)
    defer: srv.listen.close()
    let card = graphBuilderCard("http://127.0.0.1:" & $srv.port)
    var lastTask: JsonNode = nil
    let turn: A2aTurnFn = stubTurn
    let publicCard = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("GET", a2aCardPath, "", ""))
    check publicCard.startsWith("HTTP/1.1 200")
    check "\"graph-builder\"" in publicCard
    let noToken = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", a2aRpcPath, "", "{}"))
    check noToken.startsWith("HTTP/1.1 401")
    let badToken = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", a2aRpcPath, "guess", "{}"))
    check badToken.startsWith("HTTP/1.1 401")

  test "message/stream answers the turn as SSE frames":
    let srv = newA2aServer(port = 0)
    defer: srv.listen.close()
    let card = graphBuilderCard("http://127.0.0.1:" & $srv.port)
    var lastTask: JsonNode = nil
    let turn: A2aTurnFn = stubTurn
    let body = $makeA2aRequest("t1", a2aMessageStream,
      %*{"turn_id": "t1"})
    let resp = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", a2aRpcPath, "secret", body))
    check resp.startsWith("HTTP/1.1 200")
    check "text/event-stream" in resp
    check "\"kind\":\"event\"" in resp
    check "\"kind\":\"done\"" in resp
    check lastTask["status"]["state"].getStr() == "completed"

  test "tasks/get answers the last task, and refuses before any turn":
    let srv = newA2aServer(port = 0)
    defer: srv.listen.close()
    let card = graphBuilderCard("http://127.0.0.1:" & $srv.port)
    var lastTask: JsonNode = nil
    let turn: A2aTurnFn = stubTurn
    let getBody = $makeA2aRequest("g1", a2aTasksGet, %*{"id": "t1"})
    let none = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", a2aRpcPath, "secret", getBody))
    check "\"code\":-32001" in none.replace(" ", "")
    let sendBody = $makeA2aRequest("t1", a2aMessageSend, %*{"turn_id": "t1"})
    let sent = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", a2aRpcPath, "secret", sendBody))
    check sent.startsWith("HTTP/1.1 200")
    check "\"state\":\"completed\"" in sent.replace(" ", "")
    let again = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", a2aRpcPath, "secret", getBody))
    check "\"state\":\"completed\"" in again.replace(" ", "")

  test "tasks/cancel keeps the phase-1 kill-path mapping":
    let srv = newA2aServer(port = 0)
    defer: srv.listen.close()
    let card = graphBuilderCard("http://127.0.0.1:" & $srv.port)
    var lastTask: JsonNode = nil
    let turn: A2aTurnFn = stubTurn
    let body = $makeA2aRequest("c1", a2aTasksCancel, %*{"id": "t1"})
    let resp = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", a2aRpcPath, "secret", body))
    check resp.startsWith("HTTP/1.1 200")
    check "\"state\":\"canceled\"" in resp.replace(" ", "")

  test "unknown method and unknown path are honest errors":
    let srv = newA2aServer(port = 0)
    defer: srv.listen.close()
    let card = graphBuilderCard("http://127.0.0.1:" & $srv.port)
    var lastTask: JsonNode = nil
    let turn: A2aTurnFn = stubTurn
    let bogus = $makeA2aRequest("m1", "message/nope", %*{})
    let methodResp = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", a2aRpcPath, "secret", bogus))
    check "\"code\":-32601" in methodResp.replace(" ", "")
    let pathResp = rawRequest(srv, "secret", card, turn, lastTask,
      httpRequest("POST", "/nope", "secret", "{}"))
    check pathResp.startsWith("HTTP/1.1 404")

type ExchangeStub = object
  port: int
  token: string

proc serveExchangeStub(cfg: ExchangeStub) {.thread.} =
  ## Stub A2A server for the one blocking client call: bind, serve one
  ## streaming request, exit.
  var srv: A2aServer
  try:
    srv = newA2aServer(port = cfg.port)
  except OSError:
    return
  defer: srv.listen.close()
  var lastTask: JsonNode = nil
  let turn: A2aTurnFn = proc(task: JsonNode,
      emit: A2aEmit): JsonNode {.closure.} =
    let turnId = task.jget("turn_id").getStr()
    emit("event", %*{"type": "event", "payload": {"kind": "stub"}})
    let done = %*{"type": "done", "payload": {"reply": "ok",
      "turn_id": turnId}}
    emit("done", done)
    a2aTaskFromLines(turnId, @[done])
  discard handleNext(srv, cfg.token, graphBuilderCard("http://stub"), turn,
    lastTask, 15000)

proc floodStub(cfg: ExchangeStub) {.thread.} =
  ## Peer that floods bytes with no newline until the client goes away:
  ## the endpoint of the client-cap pin in the deadline suite.
  var srv = newSocket()
  try:
    srv.setSockOpt(OptReuseAddr, true)
    srv.bindAddr(Port(cfg.port), "127.0.0.1")
    srv.listen()
  except OSError:
    return
  defer: srv.close()
  var peer: Socket
  try:
    srv.accept(peer)
  except OSError:
    return
  defer: peer.close()
  let blob = "A".repeat(8192)
  try:
    while true:
      let sent = send(peer.getFd(), unsafeAddr blob[0], blob.len.cint,
        0.cint)
      if sent <= 0:
        break
  except OSError:
    discard

suite "a2a T6 client exchange":
  test "exchange reads the SSE answer as child lines":
    const stubPort = 18089
    var thread: Thread[ExchangeStub]
    createThread(thread, serveExchangeStub,
      ExchangeStub(port: stubPort, token: "tok"))
    let answer = a2aExchange(stubPort, "tok",
      a2aRequestBody("{\"turn_id\":\"t9\"}"), 15000)
    joinThread(thread)
    check answer.ok
    check answer.lines.len == 2
    check answer.lines[0]["type"].getStr() == "event"
    check answer.lines[1]["type"].getStr() == "done"
    check answer.lines[1]["payload"]["turn_id"].getStr() == "t9"

  test "exchange fails soft on a wrong token":
    const stubPort = 18090
    var thread: Thread[ExchangeStub]
    createThread(thread, serveExchangeStub,
      ExchangeStub(port: stubPort, token: "tok"))
    let answer = a2aExchange(stubPort, "guess",
      a2aRequestBody("{\"turn_id\":\"t9\"}"), 3000)
    joinThread(thread)
    check not answer.ok
    check answer.lines.len == 0

proc waitAccept(srv: Socket): Socket =
  ## Accept one connection, single-threaded: the peer already connected,
  ## so the listener is readable at once; the assert only guards the
  ## harness, it never waits out a real delay.
  var h: seq[SocketHandle] = @[srv.getFd()]
  doAssert selectRead(h, 2000) > 0
  srv.accept(result)

suite "a2a T6 client deadline":
  ## R4-A2A-DEADLINE pins, driven single-threaded: the client and the
  ## stub take turns in one thread, so no scheduler or sandbox thread
  ## stall can move the measured bound. The stub never blocks: it only
  ## reads what is already pending and writes once.

  test "a peer that stalls mid-line costs the deadline, not a hang":
    var server = newSocket()
    server.setSockOpt(OptReuseAddr, true)
    server.bindAddr(Port(18091), "127.0.0.1")
    server.listen()
    var client = newSocket()
    client.connect("127.0.0.1", Port(18091))
    var peer = waitAccept(server)
    # The full request the client posts; the server drains it so the
    # client's send always completes, then answers with a head line
    # that never terminates.
    doAssert sendBounded(client, "GET /x HTTP/1.1\r\n\r\n",
      getMonoTime() + initDuration(milliseconds = 2000))
    var got = ""
    while got.len < 19:
      var hs: seq[SocketHandle] = @[peer.getFd()]
      doAssert selectRead(hs, 2000) > 0
      # Exact remainder: a buffered chunked read would wait for more.
      got.add(peer.recv(19 - got.len))
    peer.send("HTTP/1.1 200 OK")
    let t0 = getMonoTime()
    let dl = t0 + initDuration(milliseconds = 400)
    let answer = readLineUntil(client, dl)
    let ms = (getMonoTime() - t0).inMilliseconds
    check not answer.ok
    check ms < 4000
    check ms >= 300
    client.close()
    peer.close()
    server.close()

  test "a peer flooding without a newline is capped, well before the deadline":
    const stubPort = 18094
    var thread: Thread[ExchangeStub]
    createThread(thread, floodStub, ExchangeStub(port: stubPort, token: ""))
    var client = newSocket()
    var connected = false
    for i in 1 .. 200:
      try:
        client.connect("127.0.0.1", Port(stubPort))
        connected = true
        break
      except OSError:
        sleep(50)
    doAssert connected
    let t0 = getMonoTime()
    let dl = t0 + initDuration(milliseconds = 20000)
    let answer = readLineUntil(client, dl)
    let ms = (getMonoTime() - t0).inMilliseconds
    check not answer.ok
    check ms < 12000
    client.close()
    joinThread(thread)

  test "a clean EOF ends the wait at once":
    var server = newSocket()
    server.setSockOpt(OptReuseAddr, true)
    server.bindAddr(Port(18092), "127.0.0.1")
    server.listen()
    var client = newSocket()
    client.connect("127.0.0.1", Port(18092))
    var peer = waitAccept(server)
    # The peer closes at once: nothing is ever sent.
    peer.close()
    let t0 = getMonoTime()
    let dl = t0 + initDuration(milliseconds = 2000)
    let answer = readLineUntil(client, dl)
    let ms = (getMonoTime() - t0).inMilliseconds
    check not answer.ok
    check ms < 13000
    client.close()
    server.close()

  test "a bounded send carries the whole request":
    var server = newSocket()
    server.setSockOpt(OptReuseAddr, true)
    server.bindAddr(Port(18093), "127.0.0.1")
    server.listen()
    var client = newSocket()
    client.connect("127.0.0.1", Port(18093))
    var peer = waitAccept(server)
    let body = "x".repeat(8192)
    doAssert sendBounded(client, body,
      getMonoTime() + initDuration(milliseconds = 2000))
    var got = ""
    while got.len < body.len:
      var hs: seq[SocketHandle] = @[peer.getFd()]
      doAssert selectRead(hs, 2000) > 0
      let chunk = peer.recv(body.len - got.len)
      doAssert chunk.len > 0
      got.add(chunk)
    check got == body
    client.close()
    peer.close()
    server.close()

suite "a2a T6 server deadline":
  ## R4-A2A-SLOW-REQUEST pins, driven single-threaded: the client sends
  ## its bytes first, then the server side runs inline. Budgets are
  ## generous because this sandbox delivers loopback writes over
  ## seconds; the tests pin bounded refusal (not speed), while the
  ## stall test pins the deadline itself with a tight window.

  proc driveServer(srv: A2aServer, turnRan: ref bool,
      timeoutMs: int): tuple[step: tuple[served, terminal: bool], ms: int64] =
    let card = graphBuilderCard("http://127.0.0.1:" & $srv.port)
    var lastTask: JsonNode = nil
    let turn: A2aTurnFn = proc(task: JsonNode,
        emit: A2aEmit): JsonNode {.closure.} =
      turnRan[] = true
      a2aTaskFromLines(task.jget("turn_id").getStr(), @[])
    let t0 = getMonoTime()
    let step = handleNext(srv, "secret", card, turn, lastTask, timeoutMs)
    (step: step, ms: (getMonoTime() - t0).inMilliseconds)

  proc driveBlob(blob: string,
      timeoutMs: int): tuple[served, terminal: bool, status: string,
      ran: bool, ms: int64] =
    ## One refused exchange: fresh loopback pair, blob sent up front,
    ## server driven inline, reply read back.
    let srv = newA2aServer(port = 0)
    defer: srv.listen.close()
    let client = newSocket()
    defer: client.close()
    client.connect("127.0.0.1", Port(srv.port))
    client.send(blob)
    var turnRan = new(bool)
    let res = driveServer(srv, turnRan, timeoutMs)
    let dl = getMonoTime() + initDuration(milliseconds = 10000)
    let head = readLineUntil(client, dl)
    doAssert head.ok
    (served: res.step.served, terminal: res.step.terminal,
      status: head.line, ran: turnRan[], ms: res.ms)

  test "a peer that stalls mid-line costs the deadline, not the thread":
    let r = driveBlob("POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n", 400)
    check r.served
    check not r.terminal
    check not r.ran
    check r.status.startsWith("HTTP/1.1 400")
    check r.ms >= 300
    check r.ms < 3000

  test "an unauthenticated chunk is refused on the head, before its body":
    # The declared body is never sent: only the head decides. On the old
    # path the server waited out the deadline reading it, then answered
    # 400; the bearer check now precedes any body read.
    let r = driveBlob("POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
      "Content-Length: 262144\r\n\r\n", 6000)
    check r.served
    check not r.terminal
    check not r.ran
    check r.status.startsWith("HTTP/1.1 401")
    check r.ms < 3000

  test "oversized inputs are refused bounded":
    var flood = "POST / HTTP/1.1\r\n"
    for i in 1 .. 100:
      flood.add("X-Filler-" & $i & ": abcdef\r\n")
    flood.add("\r\n")
    for blob in ["POST / HTTP/1.1\r\nHost: x\r\n" &
        "Authorization: Bearer secret\r\n" &
        "Content-Length: 99999999\r\n\r\n",
        flood, "A".repeat(a2aMaxLineBytes + 1024)]:
      let r = driveBlob(blob, 10000)
      check r.served
      check not r.terminal
      check not r.ran
      check r.status.startsWith("HTTP/1.1 400")
      check r.ms < 13000

when defined(posix):
  ## Unix-socket pins (S1, S5, S6): the same framing and `handleNext`
  ## over AF_UNIX, a minted 0700 private dir, and cleanup on exit.
  ## Paths come from the mint proc itself, under `$XDG_RUNTIME_DIR`
  ## or the temp dir, and every pin removes what it minted.

  type
    UnixStub = object
      path: string
      token: string

  proc serveUnixStub(cfg: UnixStub) {.thread.} =
    ## One streaming request over a Unix listener, then exit. Unlike
    ## `serveA2aUnix` this stub leaves the socket file behind: the
    ## test's `removeMintedA2aSocket` defer is what cleans up.
    var srv: A2aServer
    try:
      srv = newA2aServerUnix(cfg.path)
    except OSError, ValueError:
      return
    defer: srv.listen.close()
    var lastTask: JsonNode = nil
    let turn: A2aTurnFn = stubTurn
    discard handleNext(srv, cfg.token, graphBuilderCard("http://stub"), turn,
      lastTask, 15000)

  proc serveA2aUnixStub(cfg: UnixStub) {.thread.} =
    ## The real `serveA2aUnix` loop: serves one turn, then its defer
    ## unlinks the socket file on the way out.
    let turn: A2aTurnFn = stubTurn
    discard serveA2aUnix(cfg.path, cfg.token, graphBuilderCard("http://stub"),
      turn, 15000)

  proc socketPathExists(path: string): bool =
    ## Existence for a socket file: `fileExists` is false for one
    ## (it is not a regular file), so this is `getFileInfo`
    ## succeeding on a special `pcFile`.
    try:
      let info = getFileInfo(path)
      info.kind == pcFile and info.isSpecial
    except OSError:
      false

  suite "a2a unix socket":
    test "env consts name the unix gate and the socket path":
      check a2aUnixEnv == "WAKU_A2A_UNIX"
      check a2aSockEnv == "WAKU_A2A_SOCK"

    test "a unix server binds at the minted path with no port":
      let path = mintA2aSocketPath()
      defer: removeMintedA2aSocket(path)
      let srv = newA2aServerUnix(path)
      defer: srv.listen.close()
      check srv.sockPath == path
      check srv.port == 0
      check socketPathExists(path)

    test "exchange over unix reads the SSE answer as child lines":
      let path = mintA2aSocketPath()
      defer: removeMintedA2aSocket(path)
      var thread: Thread[UnixStub]
      createThread(thread, serveUnixStub, UnixStub(path: path, token: "tok"))
      let answer = a2aExchangeUnix(path, "tok",
        a2aRequestBody("{\"turn_id\":\"t9\"}"), 15000)
      joinThread(thread)
      check answer.ok
      check answer.lines.len == 2
      check answer.lines[0]["type"].getStr() == "event"
      check answer.lines[1]["type"].getStr() == "done"
      check answer.lines[1]["payload"]["turn_id"].getStr() == "t9"

    test "exchange over unix fails soft on a wrong token":
      let path = mintA2aSocketPath()
      defer: removeMintedA2aSocket(path)
      var thread: Thread[UnixStub]
      createThread(thread, serveUnixStub, UnixStub(path: path, token: "tok"))
      let answer = a2aExchangeUnix(path, "guess",
        a2aRequestBody("{\"turn_id\":\"t9\"}"), 15000)
      joinThread(thread)
      check not answer.ok
      check answer.lines.len == 0

    test "minted paths live in a fresh 0700 dir and cleanup removes both":
      let first = mintA2aSocketPath()
      let second = mintA2aSocketPath()
      defer: removeMintedA2aSocket(first)
      defer: removeMintedA2aSocket(second)
      check first != second
      check first.len < 100
      check dirExists(parentDir(first))
      check getFilePermissions(parentDir(first)) ==
        {fpUserRead, fpUserWrite, fpUserExec}
      writeFile(first, "")
      removeMintedA2aSocket(first)
      check not fileExists(first)
      check not dirExists(parentDir(first))
      # A second cleanup of what is already gone must not raise.
      removeMintedA2aSocket(first)

    test "mint refuses a root that would outgrow the sockaddr_un limit":
      let saved = getEnv("XDG_RUNTIME_DIR")
      let longRoot = getTempDir() / ("waku-a2a-long" & "x".repeat(80))
      createDir(longRoot)
      defer:
        if saved.len > 0:
          putEnv("XDG_RUNTIME_DIR", saved)
        else:
          delEnv("XDG_RUNTIME_DIR")
        try: removeDir(longRoot)
        except OSError: discard
      putEnv("XDG_RUNTIME_DIR", longRoot)
      expect ValueError:
        discard mintA2aSocketPath()
      var leftovers = 0
      for kind, path in walkDir(longRoot):
        inc leftovers
      check leftovers == 0

    test "exchange to a missing socket fails soft within the deadline":
      let path = mintA2aSocketPath()
      removeMintedA2aSocket(path)
      let t0 = getMonoTime()
      let answer = a2aExchangeUnix(path, "tok", "{}", 300)
      let ms = (getMonoTime() - t0).inMilliseconds
      check not answer.ok
      check answer.err == "a2a connect failed"
      check ms < 5000

    test "serveA2aUnix unlinks its socket file on the way out":
      let path = mintA2aSocketPath()
      defer: removeMintedA2aSocket(path)
      var thread: Thread[UnixStub]
      createThread(thread, serveA2aUnixStub,
        UnixStub(path: path, token: "tok"))
      let answer = a2aExchangeUnix(path, "tok",
        a2aRequestBody("{\"turn_id\":\"t7\"}"), 15000)
      joinThread(thread)
      check answer.ok
      check not socketPathExists(path)
