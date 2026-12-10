## A2A phase 2 (T6): the graph-builder clone served over loopback HTTP.
##
## Phase 1 (`delegation.nim`, `delegate.nim`) frames the same `v=2`
## parcel as A2A JSON-RPC over the stdio the supervisor already owns.
## Phase 2 adds the surface the design names for the future: the child
## binds 127.0.0.1 on an ephemeral port the parent reserved, serves
## `/.well-known/agent.json` (the graph-builder card) and one JSON-RPC
## endpoint guarded by a one-shot bearer token, and streams the turn as
## SSE frames.
##
## No threads and no scheduler: one request per connection, and the
## turn runs inside the request that carries it. A `tasks/get` that
## arrives mid-turn waits for it (single thread, honest); `tasks/cancel`
## keeps phase 1's mapping (cancel is the supervisor's kill path).
##
## The module is offline by construction: `serveA2a` binds a real
## loopback socket only when the entrypoint asks for it, and the tests
## drive `handleNext` over a client they connect themselves.

import std/[json, monotimes, nativesockets, net, os, strutils,
  sysrand, times]

when defined(posix):
  import std/posix

import ./delegation
import ./wire

const
  a2aCardPath* = "/.well-known/agent.json"
    ## Discovery route: public, the card names no secret.
  a2aRpcPath* = "/"
    ## The JSON-RPC endpoint the card's `url` names.
  a2aMessageStream* = "message/stream"
    ## Phase 2's streaming method: the same task, answered as SSE.
  a2aHttpEnv* = "WAKU_A2A_HTTP"
    ## Gate for the whole phase-2 path. Off keeps phase 1 byte for byte.
  a2aPortEnv* = "WAKU_A2A_PORT"
    ## The ephemeral loopback port the parent reserved for this spawn.
  a2aTokenEnv* = "WAKU_A2A_TOKEN"
    ## The one-shot bearer token the parent minted for this spawn.
  a2aUnixEnv* = "WAKU_A2A_UNIX"
    ## Gate for the Unix-socket transport, on top of `a2aHttpEnv`.
    ## Off keeps loopback TCP byte for byte.
  a2aSockEnv* = "WAKU_A2A_SOCK"
    ## The minted AF_UNIX path the parent hands the child in its env:
    ## a filesystem path in a private dir, never an abstract socket.
  a2aDeadlineEnv* = "WAKU_A2A_DEADLINE_MS"
    ## How long the child serves before giving up, always under the
    ## parent's own deadline so the parent still owns the kill.
  a2aDefaultDeadlineMs* = 120_000
  a2aMaxLineBytes* = 16384
    ## Longest request line or header the loopback server reads.
  a2aMaxHeaders* = 64
    ## Most headers read before the request is refused.
  a2aMaxBodyBytes* = 262144
    ## Largest accepted body, far above any parcel: a cap, not a budget.
  a2aClientMaxLineBytes* = 262144
    ## Longest line (status, header or SSE frame) the client reads,
    ## same scale as the largest request body: a cap, not a budget.

type
  A2aEmit* = proc(kind: string, ev: JsonNode) {.closure.}
    ## One SSE frame while a turn runs: the child line and its type.
  A2aTurnFn* = proc(task: JsonNode, emit: A2aEmit): JsonNode {.closure.}
    ## Run one turn for the parcel a request carries and answer its A2A
    ## task (`makeA2aTask`). `emit` is called once per child line, in
    ## wire order; the terminal line (`done`/`error`) ends the stream.
  A2aServer* = object
    listen*: Socket
    port*: int
    sockPath*: string
      ## The AF_UNIX path when bound over a Unix socket; `""` on the
      ## loopback TCP path, which keeps working unchanged.
  A2aExchangeFn* = proc(port: int, token, body: string, timeoutMs: int):
      tuple[ok: bool, lines: seq[JsonNode], err: string] {.closure.}
    ## One A2A request/response over loopback HTTP: tests inject a
    ## recording, live code passes `a2aExchange`.
  A2aPortFn* = proc(): int {.closure.}
    ## Reserve the ephemeral loopback port for one spawn.
  A2aTokenFn* = proc(): string {.closure.}
    ## Mint the one-shot bearer token for one spawn.

  A2aHttpRequest = object
    meth*: string
    path*: string
    auth*: string
    body*: string

proc readyRead(s: Socket, timeoutMs: int): bool =
  ## `selectRead` over the descriptor: true when a read would not block.
  ## The stdlib helper takes handles, so the socket contributes its fd.
  ## Used only to wait for a new connection on the listen socket; all
  ## data reads below use the poll-based `recv` timeout instead.
  var handles: seq[SocketHandle] = @[s.getFd()]
  selectRead(handles, timeoutMs) > 0

proc readLineBounded(client: Socket, deadline: MonoTime):
    tuple[ok, capped: bool, line: string] =
  ## One `\n`-terminated line bounded by `deadline` and `a2aMaxLineBytes`.
  ## `capped` when the line outgrew the cap: the caller refuses the
  ## request instead of growing memory. Byte-wise through the
  ## poll-based `recv` timeout, which serves from the socket buffer
  ## without waiting for more; a stall raises TimeoutError.
  var buf = ""
  while true:
    let nl = buf.find('\n')
    if nl >= 0:
      var line = buf[0 ..< nl]
      if line.endsWith("\r"):
        line = line[0 .. ^2]
      return (ok: true, capped: false, line: line)
    if buf.len > a2aMaxLineBytes:
      return (ok: false, capped: true, line: "")
    let left = (deadline - getMonoTime()).inMilliseconds.int
    if left <= 0:
      return (ok: false, capped: false, line: "")
    var chunk = ""
    try:
      discard client.recv(chunk, 1, left)
    except TimeoutError, OSError:
      return (ok: false, capped: false, line: "")
    if chunk.len == 0:
      return (ok: false, capped: false, line: "")
    buf.add(chunk)

proc a2aHttpOn*(value: string): bool =
  ## The `WAKU_A2A_HTTP` switch, spelled like `config.nim`'s switches.
  value in ["1", "true", "yes"]

proc graphBuilderCard*(url: string): JsonNode =
  ## The card `/.well-known/agent.json` serves: the same graph-builder
  ## role phase 1 runs, now discoverable. No secret, no target, no model.
  %*{
    "name": "graph-builder",
    "description": "Drafts and dry-run validates one skill graph from a " &
      "parent-curated parcel. Read-only: the orchestrator writes state.db " &
      "and a human compiles the plugin.",
    "url": url,
    "version": "1.0",
    "capabilities": {"streaming": true, "pushNotifications": false},
    "defaultInputModes": ["application/json"],
    "defaultOutputModes": ["application/json", "text/event-stream"],
    "skills": [{
      "id": "skill-graph",
      "name": "Skill graph authoring",
      "description": "Draft a skill graph manifest and validate it " &
        "without compiling."}]}

proc randomHex(byteCount: int): string =
  ## `byteCount` OS-random bytes as lowercase hex: the one entropy
  ## spelling the token and the socket-directory suffix share.
  const hexDigits = "0123456789abcdef"
  let raw = urandom(byteCount)
  result = newStringOfCap(raw.len * 2)
  for b in raw:
    result.add(hexDigits[int(b) shr 4])
    result.add(hexDigits[int(b) and 0x0f])

proc mintA2aToken*(): string =
  ## 32 random bytes as lowercase hex: unguessable on loopback, minted
  ## per spawn, never stored and never logged. Raises `OSError` when
  ## the OS entropy source is unavailable, and the caller then keeps
  ## the stdio path instead of running with a weak token.
  randomHex(32)

proc mintA2aSocketPath*(): string =
  ## A fresh `<base>/waku-a2a-<rand>/s.sock`: `base` is
  ## `$XDG_RUNTIME_DIR` when set, else the temp dir. The private dir
  ## is created mode 0700 (the `mkdir` mode is umask-masked, so a
  ## `chmod` pins it) and the random suffix is OS entropy, so a
  ## collision retries instead of sharing a directory. Raises
  ## `OSError` on failure: the supervisor then fails open to stdio.
  when defined(posix):
    let runtime = getEnv("XDG_RUNTIME_DIR")
    let root = if runtime.len > 0: runtime else: getTempDir()
    for _ in 0 ..< 100:
      let dir = root / ("waku-a2a-" & randomHex(8))
      if posix.mkdir(dir.cstring, 0o700) == 0:
        if posix.chmod(dir.cstring, 0o700) != 0:
          let err = osLastError()
          try: removeDir(dir)
          except OSError: discard
          raiseOSError(err)
        let path = dir / "s.sock"
        if path.len > 100:
          # Past the sockaddr_un limit the bind could only fail later,
          # after the parent burned its whole exchange deadline
          # retrying: refuse here so the supervisor falls open now.
          try: removeDir(dir)
          except CatchableError: discard
          raise newException(ValueError,
            "a2a socket path too long: " & path)
        return path
      let err = osLastError()
      if err != OSErrorCode(EEXIST):
        raiseOSError(err)
    raise newException(OSError,
      "a2a: could not mint a private socket directory under " & root)
  else:
    raise newException(OSError,
      "a2a unix sockets are unavailable on this platform")

proc removeMintedA2aSocket*(path: string) =
  ## Best-effort cleanup of a minted socket: the socket file, then
  ## its private dir if it is empty now. Never raises: cleanup runs
  ## on every exit path, including the ones that already failed.
  try:
    removeFile(path)
  except CatchableError:
    discard
  let dir = parentDir(path)
  if dir.len == 0:
    return
  try:
    removeDir(dir)
  except CatchableError:
    discard

proc tokenEqual*(a, b: string): bool =
  ## Constant-time compare, the `hmac.compare_digest` port this repo
  ## already uses for signatures: a mismatch never short-circuits on
  ## content. An empty token is never valid.
  if a.len == 0 or a.len != b.len:
    return false
  var diff = 0
  for i in 0 ..< a.len:
    diff = diff or (ord(a[i]) xor ord(b[i]))
  diff == 0

proc reserveLoopbackPort*(): int =
  ## Ask the kernel for a free loopback port and hand it on. The probe
  ## closes before the child binds: a tiny race, and a bind failure
  ## there is exactly why the child falls back to stdio.
  let probe = newSocket()
  try:
    probe.bindAddr(Port(0), "127.0.0.1")
    result = int(probe.getLocalAddr()[1])
  finally:
    probe.close()

proc newA2aServer*(host = "127.0.0.1", port = 0): A2aServer =
  ## Bind and listen on an ephemeral port (`0`) or the reserved one.
  ## Raises `OSError` like the socket does: the caller fails open.
  result.listen = newSocket()
  result.listen.setSockOpt(OptReuseAddr, true)
  result.listen.bindAddr(Port(port), host)
  result.listen.listen()
  result.port = int(result.listen.getLocalAddr()[1])

proc newUnixStreamSocket(): Socket =
  ## `socket(AF_UNIX, SOCK_STREAM, 0)` as a `net.Socket`. The raw
  ## call is needed: every `newSocket` overload either defaults the
  ## protocol to IPPROTO_TCP, which the kernel refuses on AF_UNIX
  ## (EPROTONOSUPPORT), or range-checks a cint protocol against the
  ## TCP `Protocol` enum, which has no 0. The fd overload then wraps
  ## it with the AF_UNIX domain `accept` inherits.
  when defined(posix):
    let fd = posix.socket(posix.AF_UNIX, posix.SOCK_STREAM, 0)
    if cast[cint](fd) < 0:
      raiseOSError(osLastError())
    newSocket(fd, cast[Domain](posix.AF_UNIX))
  else:
    raise newException(OSError,
      "a2a unix sockets are unavailable on this platform")

proc newA2aServerUnix*(path: string): A2aServer =
  ## Bind and listen on the AF_UNIX socket at `path`, the stream the
  ## same `handleNext` then serves. Raises `OSError` like
  ## `newA2aServer` (and `ValueError` when `path` outgrows the
  ## `sockaddr_un` limit): the caller fails open.
  when defined(posix):
    result.listen = newUnixStreamSocket()
    try:
      result.listen.bindUnix(path)
      result.listen.listen()
    except CatchableError:
      # Partial bind (bound but listen failed): do not leak the fd
      # or leave the socket file behind for the caller to trip on.
      try: result.listen.close()
      except CatchableError: discard
      try: removeFile(path)
      except CatchableError: discard
      raise
    result.sockPath = path
    result.port = 0
  else:
    raise newException(OSError,
      "a2a unix sockets are unavailable on this platform")

proc a2aSseFrame*(kind: string, ev: JsonNode): string =
  ## One SSE frame: `data: {"kind": kind, ...ev}\n\n`, the dashboard's
  ## shape (`kind` first, the event's own fields over it).
  var obj = newJObject()
  obj["kind"] = %kind
  if ev.kind == JObject:
    for k, v in ev:
      obj[k] = v
  "data: " & $obj & "\n\n"

proc a2aTaskFromLines*(taskId: string, lines: seq[JsonNode]): JsonNode =
  ## The `tasks/get` result one finished child turn describes: the
  ## `done` payload as artifacts, the `event`/`text` payloads as events,
  ## the `cost` payloads as cost. `completed` needs a `done` line; an
  ## `error` line (or nothing) is `failed`, so no empty turn reads as
  ## success.
  var artifacts = %*{}
  var events = newJArray()
  var cost = newJArray()
  var state = "failed"
  for line in lines:
    if line.kind != JObject:
      continue
    let payload = line.jget("payload")
    case line.jget("type").getStr()
    of "done":
      if payload.kind == JObject:
        artifacts = payload
      state = "completed"
    of "event", "text":
      events.add(payload)
    of "cost":
      cost.add(payload)
    of "error":
      state = "failed"
    else:
      discard
  makeA2aTask(taskId, state, artifacts, events, cost)

proc rpcResult(id, answer: JsonNode): JsonNode =
  %*{"jsonrpc": a2aJsonRpcVersion, "id": id, "result": answer}

proc rpcError(id: JsonNode, code: int, message: string): JsonNode =
  %*{"jsonrpc": a2aJsonRpcVersion, "id": id,
      "error": {"code": code, "message": message}}

proc bearerToken(header: string): string =
  ## The token in `Authorization: Bearer <token>`; the scheme is
  ## case-insensitive, anything else is no token.
  let parts = header.split(' ')
  if parts.len == 2 and parts[0].toLowerAscii() == "bearer":
    parts[1]
  else:
    ""

proc sendHttp(client: Socket, status, contentType, body: string) =
  client.send("HTTP/1.1 " & status & "\r\nContent-Type: " & contentType &
    "\r\nContent-Length: " & $body.len & "\r\nConnection: close\r\n\r\n" &
    body)

proc sendSseHead(client: Socket) =
  client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
    "Cache-Control: no-cache\r\nConnection: close\r\n\r\n")

proc readHttpHead(client: Socket, deadline: MonoTime):
    tuple[ok: bool, req: A2aHttpRequest, contentLen: int] =
  ## The request line and headers, bounded by `deadline`: capped lines
  ## and a capped header count. The head alone decides the card route,
  ## the RPC route and the bearer check in `handleNext`; the body is
  ## read afterwards, only for an authenticated RPC request, so an
  ## unauthenticated peer cannot make the server buffer up to the body
  ## cap before being refused.
  let start = readLineBounded(client, deadline)
  if not start.ok:
    return
  let parts = start.line.split(' ')
  if parts.len < 2:
    return
  result.req.meth = parts[0].toUpperAscii()
  result.req.path = parts[1]
  var headers = 0
  while true:
    let got = readLineBounded(client, deadline)
    if not got.ok:
      return
    if got.line.strip().len == 0:
      break
    inc headers
    if headers > a2aMaxHeaders:
      return
    let pair = got.line.split(":", 1)
    if pair.len != 2:
      continue
    let name = pair[0].strip().toLowerAscii()
    let value = pair[1].strip()
    case name
    of "authorization":
      result.req.auth = value
    of "content-length":
      try: result.contentLen = parseInt(value)
      except ValueError: result.contentLen = 0
    else:
      discard
  result.ok = true

proc readHttpBody(client: Socket, deadline: MonoTime, contentLen: int):
    tuple[ok: bool, body: string] =
  ## The declared body, capped and deadline-bound like the head. An
  ## out-of-range `Content-Length` is refused before a byte is read.
  if contentLen < 0 or contentLen > a2aMaxBodyBytes:
    return
  while result.body.len < contentLen:
    let left = (deadline - getMonoTime()).inMilliseconds.int
    if left <= 0:
      return
    var chunk = ""
    try:
      discard client.recv(chunk, 1, left)
    except TimeoutError, OSError:
      return
    if chunk.len == 0:
      return
    result.body.add(chunk)
  result.ok = true

proc handleNext*(srv: A2aServer, token: string, card: JsonNode,
    turn: A2aTurnFn, lastTask: var JsonNode, timeoutMs: int):
    tuple[served, terminal: bool] =
  ## Serve at most one request. `served` is false when nothing connected
  ## before `timeoutMs`; `terminal` is true once the turn-bearing request
  ## was answered, which ends the caller's loop. Past `accept` every
  ## read is bounded by the same deadline, so a stalling peer cannot
  ## pin the sole server thread past it.
  if timeoutMs <= 0 or not readyRead(srv.listen, timeoutMs):
    return (served: false, terminal: false)
  var client: Socket
  try:
    srv.listen.accept(client)
  except OSError:
    return (served: false, terminal: false)
  defer: client.close()
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  let head = readHttpHead(client, deadline)
  if not head.ok:
    try: sendHttp(client, "400 Bad Request", "application/json", "{}")
    except OSError: discard
    return (served: true, terminal: false)
  let req = head.req
  if req.meth == "GET" and req.path == a2aCardPath:
    try: sendHttp(client, "200 OK", "application/json", $card)
    except OSError: discard
    return (served: true, terminal: false)
  if req.meth != "POST" or req.path != a2aRpcPath:
    try: sendHttp(client, "404 Not Found", "application/json", "{}")
    except OSError: discard
    return (served: true, terminal: false)
  if not tokenEqual(bearerToken(req.auth), token):
    try: sendHttp(client, "401 Unauthorized", "application/json", "{}")
    except OSError: discard
    return (served: true, terminal: false)
  let bodyRead = readHttpBody(client, deadline, head.contentLen)
  if not bodyRead.ok:
    try: sendHttp(client, "400 Bad Request", "application/json", "{}")
    except OSError: discard
    return (served: true, terminal: false)
  var request: JsonNode
  try:
    request = parseJson(bodyRead.body)
  except JsonParsingError:
    request = nil
  if request.isNil or request.kind != JObject:
    try:
      sendHttp(client, "400 Bad Request", "application/json",
        $rpcError(nil, -32700, "parse error"))
    except OSError: discard
    return (served: true, terminal: false)
  let id = request.jget("id")
  let meth = request.jget("method").getStr()
  let params = request.jget("params")
  case meth
  of a2aMessageSend, a2aMessageStream:
    let stream = meth == a2aMessageStream
    var sawTerminal = false
    var broken = false
    let emit: A2aEmit = proc(kind: string, ev: JsonNode) {.closure.} =
      # Only a streaming request has a body to write frames into; a
      # `message/send` answers the task as one JSON result instead.
      if not stream or sawTerminal or broken:
        return
      try:
        client.send(a2aSseFrame(kind, ev))
      except OSError:
        broken = true
      if kind in ["done", "error"]:
        sawTerminal = true
    if stream:
      try: sendSseHead(client)
      except OSError:
        return (served: true, terminal: false)
    var task: JsonNode = nil
    # The turn is a caller closure on this same thread: no GC state is
    # shared across threads, only the socket the emit closure writes.
    {.cast(gcsafe).}:
      task = turn(params, emit)
    lastTask = task
    if stream:
      if not sawTerminal and not broken:
        # Never leave a subscriber without its terminal frame.
        let fallback = %*{"type": "error", "payload": {
          "message": "turn ended without a terminal line"}}
        try: client.send(a2aSseFrame("error", fallback))
        except OSError: discard
    else:
      try: sendHttp(client, "200 OK", "application/json", $rpcResult(id, task))
      except OSError: discard
    return (served: true, terminal: true)
  of a2aTasksGet:
    let answer =
      if lastTask.isNil: rpcError(id, -32001, "task not found")
      else: rpcResult(id, lastTask)
    try: sendHttp(client, "200 OK", "application/json", $answer)
    except OSError: discard
    return (served: true, terminal: false)
  of a2aTasksCancel:
    # Phase 1's mapping: cancel is the supervisor's kill path. With no
    # live registry, answer the task as canceled and let the parent's
    # deadline do the killing.
    let canceled = makeA2aTask(params.jget("id").getStr(), "canceled",
      %*{}, newJArray(), newJArray())
    lastTask = canceled
    try: sendHttp(client, "200 OK", "application/json", $rpcResult(id, canceled))
    except OSError: discard
    return (served: true, terminal: false)
  else:
    try:
      sendHttp(client, "200 OK", "application/json",
        $rpcError(id, -32601, "method not found"))
    except OSError: discard
    return (served: true, terminal: false)

proc serveA2aBound(srv: A2aServer, token: string, card: JsonNode,
    turn: A2aTurnFn, deadlineMs: int): tuple[bound, terminal: bool] =
  ## Serve on an already-bound listener until one turn-bearing
  ## request is answered or the deadline expires. Shared by the TCP
  ## and Unix entrypoints so neither loop can drift from the other.
  var lastTask: JsonNode = nil
  let deadline = getMonoTime() + initDuration(milliseconds = deadlineMs)
  while true:
    let left = (deadline - getMonoTime()).inMilliseconds.int
    if left <= 0:
      return (bound: true, terminal: false)
    let step = handleNext(srv, token, card, turn, lastTask, left)
    if step.terminal:
      return (bound: true, terminal: true)

proc serveA2a*(port: int, token: string, card: JsonNode, turn: A2aTurnFn,
    deadlineMs = a2aDefaultDeadlineMs): tuple[bound, terminal: bool] =
  ## Bind and serve until one turn-bearing request is answered or the
  ## deadline expires. `bound: false` means the port was taken: the
  ## caller keeps its phase-1 stdio path. A bound server that expires
  ## reports `terminal: false` and the caller just exits.
  var srv: A2aServer
  try:
    srv = newA2aServer(port = port)
  except OSError:
    return (bound: false, terminal: false)
  defer: srv.listen.close()
  serveA2aBound(srv, token, card, turn, deadlineMs)

proc serveA2aUnix*(path: string, token: string, card: JsonNode,
    turn: A2aTurnFn,
    deadlineMs = a2aDefaultDeadlineMs): tuple[bound, terminal: bool] =
  ## Bind `path` and serve like `serveA2a`, then unlink the socket
  ## file on the way out: `bindUnix` never removes a stale file, so
  ## the child is the one that never leaves its socket behind.
  ## `bound: false` means the bind failed (or this build has no Unix
  ## sockets): the caller keeps its phase-1 stdio path.
  when defined(posix):
    var srv: A2aServer
    try:
      srv = newA2aServerUnix(path)
    except OSError, ValueError:
      return (bound: false, terminal: false)
    defer:
      try: srv.listen.close()
      except OSError: discard
      try: removeFile(path)
      except OSError: discard
    serveA2aBound(srv, token, card, turn, deadlineMs)
  else:
    (bound: false, terminal: false)

proc a2aRequestBody*(parcelText: string): string =
  ## The JSON-RPC `message/stream` request the parent posts: the same
  ## `v=2` parcel phase 1 writes on stdin, as `params`. An unreadable
  ## line rides as `{}` so the child's parser is the one that answers.
  var parcel: JsonNode
  try:
    parcel = parseJson(parcelText.strip())
  except JsonParsingError:
    parcel = %*{}
  if parcel.kind != JObject:
    parcel = %*{}
  $makeA2aRequest(parcel.jget("turn_id").getStr(), a2aMessageStream, parcel)

proc readyWrite(s: Socket, timeoutMs: int): bool =
  ## Mirror of `readyRead`: true when a send would not block.
  var handles: seq[SocketHandle] = @[s.getFd()]
  selectWrite(handles, timeoutMs) > 0

proc sendBounded*(client: Socket, data: string, deadline: MonoTime): bool =
  ## Send all of `data` without crossing `deadline`: wait writable in
  ## slices, then write only what the kernel takes per pass. A peer
  ## that stops reading costs the deadline instead of a hang. Returns
  ## false on expiry or socket error.
  var rest = data
  var sent = 0
  while sent < rest.len:
    let left = (deadline - getMonoTime()).inMilliseconds.int
    if left <= 0 or not readyWrite(client, left):
      return false
    let n =
      try:
        # Raw handle send: writes what fits without the stdlib's
        # internal blocking loop, at least one byte once writable.
        send(client.getFd(), unsafeAddr rest[sent], rest.len - sent, 0.cint)
      except OSError:
        return false
    if n <= 0:
      return false
    sent += n
  true

proc readLineUntil*(client: Socket, deadline: MonoTime):
    tuple[ok, capped: bool, line: string] =
  ## One line bounded by the exchange deadline and by
  ## `a2aClientMaxLineBytes`: wait readable in slices and consume only
  ## what arrived, so a peer that stalls mid-line or goes silent costs
  ## the deadline instead of a hang, and a peer that floods without a
  ## newline is refused at the cap instead of growing `buf` until the
  ## deadline. `capped` distinguishes the two; every caller fails soft
  ## either way. A clean EOF ends the wait at once instead of spinning
  ## on empty reads. Bytes are consumed one at a time: Nim's buffered
  ## `recv(size)` waits for the full `size`, so a chunked read would
  ## hang on a short line the peer keeps open.
  var buf = ""
  while true:
    let nl = buf.find('\n')
    if nl >= 0:
      if nl > a2aClientMaxLineBytes:
        return (ok: false, capped: true, line: "")
      var line = buf[0 ..< nl]
      if line.endsWith("\r"):
        line = line[0 .. ^2]
      return (ok: true, capped: false, line: line)
    if buf.len > a2aClientMaxLineBytes:
      return (ok: false, capped: true, line: "")
    let left = (deadline - getMonoTime()).inMilliseconds.int
    if left <= 0 or not readyRead(client, left):
      return (ok: false, capped: false, line: "")
    var chunk = ""
    try:
      # One byte: the buffered socket serves it from its internal
      # buffer without waiting for more, and EOF still reads as empty.
      chunk = client.recv(1)
    except OSError:
      return (ok: false, capped: false, line: "")
    if chunk.len == 0:
      return (ok: false, capped: false, line: "")
    buf.add(chunk)

proc a2aExchangeConnected(client: Socket, token, body: string,
    deadline: MonoTime):
    tuple[ok: bool, lines: seq[JsonNode], err: string] =
  ## The post-connect half of one exchange: POST the request and
  ## read the SSE answer as child lines, bounded by `deadline`.
  ## `ok` only when a terminal child line (`done`/`error`) arrived:
  ## every failure is soft, so the caller falls back or fails open.
  ## The caller owns `client` (its close) and the deadline; TCP and
  ## Unix share this half so the framing cannot drift between them.
  let request = "POST " & a2aRpcPath & " HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
    "Authorization: Bearer " & token & "\r\nAccept: text/event-stream" &
    "\r\nContent-Type: application/json\r\nContent-Length: " & $body.len &
    "\r\nConnection: close\r\n\r\n" & body
  if not sendBounded(client, request, deadline):
    return (ok: false, lines: @[], err: "a2a send failed: deadline " &
      "exceeded or socket closed")
  const capErr = "a2a line exceeded the client cap"
  let head = readLineUntil(client, deadline)
  if head.capped:
    return (ok: false, lines: @[], err: capErr)
  if not head.ok or not head.line.startsWith("HTTP/1.1 200"):
    return (ok: false, lines: @[], err: "a2a status: " & head.line)
  while true:
    let header = readLineUntil(client, deadline)
    if header.capped:
      return (ok: false, lines: @[], err: capErr)
    if not header.ok or header.line.strip().len == 0:
      break
  var lines: seq[JsonNode] = @[]
  var terminal = false
  while not terminal:
    let got = readLineUntil(client, deadline)
    if got.capped:
      return (ok: false, lines: lines, err: capErr)
    if not got.ok:
      break
    let line = got.line.strip()
    if not line.startsWith("data:"):
      continue
    try:
      let node = parseJson(line[5 .. ^1].strip())
      if node.kind == JObject:
        lines.add(node)
        if node.jget("type").getStr() in ["done", "error"]:
          terminal = true
    except JsonParsingError:
      discard
  if not terminal:
    return (ok: false, lines: lines,
      err: "a2a stream ended without a terminal line")
  (ok: true, lines: lines, err: "")

proc a2aExchange*(port: int, token, body: string, timeoutMs: int):
    tuple[ok: bool, lines: seq[JsonNode], err: string] =
  ## POST one JSON-RPC request over loopback TCP and read the SSE
  ## answer as child lines; see `a2aExchangeConnected` for the exchange
  ## itself. The connect retries until `timeoutMs` because the child
  ## may still be binding when the parent first tries.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var client: Socket
  var connected = false
  while not connected and getMonoTime() < deadline:
    try:
      client = newSocket()
      client.connect("127.0.0.1", Port(port))
      connected = true
    except OSError:
      # Socket creation included: fd exhaustion must cost deadline
      # retries, never reach the caller as a raise.
      # A socket that was never created (nil on the first attempt)
      # has nothing to close.
      if not client.isNil:
        try: client.close()
        except OSError: discard
      sleep(50)
  if not connected:
    return (ok: false, lines: @[], err: "a2a connect failed")
  defer: client.close()
  a2aExchangeConnected(client, token, body, deadline)

proc a2aExchangeUnix*(path, token, body: string, timeoutMs: int):
    tuple[ok: bool, lines: seq[JsonNode], err: string] =
  ## POST one JSON-RPC request over the AF_UNIX socket at `path`;
  ## the connect-retry mirror of `a2aExchange` (a path past the
  ## `sockaddr_un` limit, a missing socket file and a taken socket
  ## all cost deadline retries, never a raise), then the same
  ## post-connect exchange. On a build without Unix sockets it is a
  ## soft `ok: false`, like a connect that never succeeded.
  when defined(posix):
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    var client: Socket
    var connected = false
    while not connected and getMonoTime() < deadline:
      try:
        client = newUnixStreamSocket()
        client.connectUnix(path)
        connected = true
      except OSError, ValueError:
        # Socket creation included, and `ValueError` is the library
        # refusing an over-long path: both must cost deadline
        # retries, never reach the caller as a raise. A socket that
        # was never created (nil on the first attempt) has nothing
        # to close.
        if not client.isNil:
          try: client.close()
          except OSError: discard
        sleep(50)
    if not connected:
      return (ok: false, lines: @[], err: "a2a connect failed")
    defer: client.close()
    a2aExchangeConnected(client, token, body, deadline)
  else:
    (ok: false, lines: @[], err: "a2a connect failed")
