## The server loop: the port walk, the socket transport
## (`serveOne`/`defaultServe`), the WebSocket push tick and
## `prepareDashboard`/`runDashboardCmd`. Moved verbatim out
## of `dashboard.nim` (module-split slice 3, T7);
## `dashboard.nim` imports and re-exports this module so
## `import dashboard` keeps every name it had. `bindHost` and
## `dashboardPort` (with `defaultHost`/`defaultPort`) moved
## here from above the old 8b banner: `prepareDashboard` is
## their only caller.

import std/json
import std/math
import std/monotimes
import std/nativesockets
import std/net
import std/strutils
import std/syncio
import std/tables

import ../ws
import ./deps
import ./status
import ./actions

const
  defaultHost* = "127.0.0.1"
    ## Loopback unless told otherwise — the dashboard has no auth.
  defaultPort* = 7777

proc bindHost*(env: Table[string, string]): string =
  ## Port of `bind_host()` minus the warning print: loopback unless
  ## `WAKU_DASHBOARD_HOST` says otherwise (the caller warns — the
  ## dashboard has no auth and the SQL console runs arbitrary SQL).
  result = env.getOrDefault("WAKU_DASHBOARD_HOST", "").strip()
  if result.len == 0:
    return defaultHost
  return result

proc dashboardPort*(env: Table[string, string]): int =
  ## Port precedence: `WAKU_DASHBOARD_PORT`, then the conventional
  ## `PORT` (deploy platforms and IDE preview panes), then 7777.
  ## The walk past a busy port is `pickPort` below.
  for name in ["WAKU_DASHBOARD_PORT", "PORT"]:
    let raw = env.getOrDefault(name, "").strip()
    if raw.len == 0:
      continue
    try:
      return parseInt(raw)
    except ValueError:
      return defaultPort
  return defaultPort

# ---------------------------------------------------------------------------
# Server loop: port walk, gateway lifecycle, accept loop.
#
# Single-threaded by design (see the divergence in the phase task file):
# one local user, and turns already serialize behind the chat seam, so a
# streaming turn briefly queues the polls behind it — the same posture as
# the single-threaded gateways. Threaded accept is a follow-up, not a
# silent behaviour change. The WebSocket push loop rides the idle wait:
# `defaultServe` selects over the listener with a short timeout and
# ticks push clients between accepts — still one thread, still one
# request at a time.

proc pickPort*(base: int, taken: PortTakenFn): int =
  ## Walk `base .. base+9` past busy ports, like Python's `main` loop.
  ## All ten busy raises with Python's message (en dash included).
  for port in base ..< base + 10:
    if not taken(port):
      return port
  raise newException(CatchableError,
    "no free port in " & $base & "–" & $(base + 9))

proc defaultPortTaken*(port: int, host = "127.0.0.1"): bool =
  ## True while something answers on `host:port`: a throwaway bind that
  ## closes at once. Loopback only, never egress.
  var sock = newSocket()
  try:
    sock.bindAddr(Port(port), host)
    sock.close()
    return false
  except OSError:
    return true

proc isStreamTarget*(target: string): bool =
  ## POST paths answered as `text/event-stream` (8b live + 8c/8d 501s).
  target in ["/api/chat/stream", "/api/graph/stream",
    "/api/compare/stream", "/api/judgment-arena/stream",
    "/api/memory-arena/stream"]

proc sendResponse(client: Socket, status: int, ctype, body: string) =
  ## Minimal HTTP/1.1 response, always `Connection: close` — no
  ## keep-alive, no chunking, so framing is one Content-Length.
  let reason =
    if status == 200: "OK"
    elif status == 400: "Bad Request"
    elif status == 403: "Forbidden"
    elif status == 404: "Not Found"
    elif status == 501: "Not Implemented"
    else: "OK"
  client.send("HTTP/1.1 " & $status & " " & reason & "\r\n" &
    "Content-Type: " & ctype & "\r\n" &
    "Content-Length: " & $body.len & "\r\n" &
    "Connection: close\r\n\r\n" & body)

proc nowMonoMs*(): int64 =
  ## Monotonic milliseconds: the push loop's clock (cadences and the
  ## reap window), never wall time a trace could disagree with.
  getMonoTime().ticks div 1_000_000

proc wsIsUpgradeAttempt*(headers: Table[string, string]): bool =
  ## True when the request asks for the WebSocket upgrade at all
  ## (`Upgrade: websocket`), whatever else it carries. Callers that
  ## pass `allowWs = false` refuse even attempts; the serving loops
  ## validate via `wsUpgradeKey` before registering anything.
  "websocket" in headers.getOrDefault("upgrade", "").toLowerAscii()

proc wsUpgradeKey*(headers: Table[string, string]): string =
  ## The `Sec-WebSocket-Key` of a valid upgrade, else `""`. Valid:
  ## Upgrade websocket, Connection carrying the upgrade token, a
  ## key, version 13 when sent, and an Origin (when a browser
  ## sends one) naming this very host — a cross-origin page must
  ## not ride this unauthenticated loopback channel to read trace
  ## events. A client with no Origin (non-browser) is allowed.
  if not wsIsUpgradeAttempt(headers):
    return ""
  if "upgrade" notin headers.getOrDefault("connection", "").toLowerAscii():
    return ""
  let version = headers.getOrDefault("sec-websocket-version", "")
  if version.len > 0 and version != "13":
    return ""
  let key = headers.getOrDefault("sec-websocket-key", "")
  if key.len == 0:
    return ""
  let origin = headers.getOrDefault("origin", "")
  if origin.len > 0:
    var originHost = origin
    for scheme in ["https://", "http://"]:
      if originHost.startsWith(scheme):
        originHost = originHost[scheme.len ..< originHost.len]
        break
    let slash = originHost.find('/')
    if slash >= 0:
      originHost = originHost[0 ..< slash]
    if originHost.toLowerAscii() !=
        headers.getOrDefault("host", "").toLowerAscii():
      return ""
  key

proc serveOne*(srv: var DashboardServer, client: Socket,
    allowWs = true): bool =
  ## One connection: parse the request line + headers + Content-Length
  ## body, dispatch to the pure handlers, write the answer, return. The
  ## caller closes (and swallows disconnects — the browser navigating
  ## away mid-stream is normal, like Python's BrokenPipeError pass) —
  ## except a WebSocket upgrade, which returns true with the socket
  ## registered in `srv.wsClients`: ownership passes to the push loop
  ## and the caller must not close it. `allowWs = false` is the
  ## posture for a caller whose loop never ticks push clients: it
  ## refuses upgrades so the dashboard client keeps polling there.
  ## Both shipped loops pass true and tick once per pass.
  let parts = client.recvLine().strip().split(' ')
  if parts.len < 2:
    return false
  let meth = parts[0]
  let target = parts[1]
  var headers = initTable[string, string]()
  while true:
    let line = client.recvLine()
    if line.strip().len == 0:
      break
    let colon = line.find(':')
    if colon > 0:
      headers[line[0 ..< colon].strip().toLowerAscii()] =
        line[colon + 1 .. ^1].strip()
  if meth == "GET" and splitTarget(target)[0] == "/api/ws" and
      wsIsUpgradeAttempt(headers):
    let key = wsUpgradeKey(headers)
    if not allowWs or key.len == 0:
      sendResponse(client, 403, "application/json",
        $(%*{"error": "websocket push refused"}))
      return false
    client.send(wsServerHandshake(key))
    let now = nowMonoMs()
    srv.wsClients.add(WsPushClient(sock: client, buffer: "",
      cursor: 0, hasCursor: false, lastSeenMs: now, lastPingMs: now,
      lastDirtyMs: now, lastEventMs: now))
    return true
  var length = 0
  try:
    length = parseInt(headers.getOrDefault("content-length", "0"))
  except ValueError:
    discard
  if length < 0:
    length = 0
  var body = ""
  var remaining = length
  while remaining > 0:
    let part = client.recv(remaining)
    if part.len == 0:
      break
    body.add(part)
    remaining -= part.len
  if meth == "GET":
    let (st, ct, b) = handleGet(srv.deps, target)
    sendResponse(client, st, ct, b)
  elif meth == "POST" and isStreamTarget(target):
    client.send("HTTP/1.1 200 OK\r\n" &
      "Content-Type: text/event-stream\r\n" &
      "Cache-Control: no-cache\r\n" &
      "Connection: close\r\n\r\n")
    proc emitFrame(frame: string) =
      client.send(frame)
    discard handleStream(srv.deps, target, body, emitFrame)
  elif meth == "POST":
    let (st, ct, b) = handlePost(srv.deps, target, body)
    sendResponse(client, st, ct, b)
  else:
    sendResponse(client, 404, "application/json",
      $(%*{"error": "unknown api path"}))
  false

proc wsSendFrame(c: var WsPushClient, opcode: int,
    payload: string): bool =
  ## One whole frame out, or false when the peer is gone. `send` may
  ## write short, so the remainder loops until it is all out.
  let wire = encodeWsFrame(opcode, payload)
  var sent = 0
  try:
    while sent < wire.len:
      let n = c.sock.send(cast[pointer](addr wire[sent]),
        wire.len - sent)
      if n <= 0:
        return false
      sent += n
  except OSError:
    return false
  true

proc wsDrainClient(c: var WsPushClient, nowMs: int64): bool =
  ## Inbound pass: every complete client frame already arrived.
  ## Ping is answered pong (payload echoed), pong refreshes
  ## liveness by arriving, close ends the client. Data frames are
  ## ignored — the push channel is one-way; a fragment tail is
  ## consumed and dropped with the rest. False = the peer is gone
  ## or the bytes were not frames. The 1ms poll recv is the A2A
  ## reader's pattern: byte-wise with a first-byte timeout, no
  ## `selectRead` on data sockets (unreliable in this sandbox; it
  ## earns its keep only on the listener below), and no wide
  ## `recv` — a sized recv waits to fill its buffer and would
  ## strand a short control frame inside the timeout.
  var drained = 0
  while drained < 65_536:
    var byte = ""
    try:
      discard c.sock.recv(byte, 1, 1)
    except TimeoutError:
      return true
    except OSError:
      return false
    if byte.len == 0:
      return false
    inc drained
    c.lastSeenMs = nowMs
    c.buffer.add(byte)
    while true:
      let size = wsFrameSize(c.buffer)
      if size == -2:
        # Oversize announced at the header (OCR followups T3): refuse
        # the frame — and the client — instead of buffering its body
        # without bound. False reaps the client in wsTick, exactly
        # like a garbled or closed peer. -1 below still means
        # "header incomplete, keep waiting" and is untouched.
        return false
      if size < 0 or c.buffer.len < size:
        break
      var frame: WsFrame
      try:
        frame = decodeWsFrame(c.buffer)
      except ValueError:
        return false
      c.buffer = if size == c.buffer.len: ""
        else: c.buffer[size ..< c.buffer.len]
      case frame.opcode:
      of wsOpPing:
        if not wsSendFrame(c, wsOpPong, frame.payload):
          return false
      of wsOpClose:
        return false
      else:
        discard
  true

proc wsTick*(srv: var DashboardServer, nowMs: int64) =
  ## One push pass over the registered clients, paced by the
  ## injected clock: drain inbound control frames, push new trace
  ## events past each client's cursor, fire the dirty tick on its
  ## 5s cadence (the client's cue to refetch `/api/data`), ping on
  ## 30s, and reap whatever closed, garbled, or went silent past
  ## the 90s pong window. Called once per pass by both serve loops
  ## (`defaultServe` and the rig's `multiplexPass`), so a registered
  ## client never waits on a push that cannot come.
  var i = srv.wsClients.len - 1
  while i >= 0:
    var alive = wsDrainClient(srv.wsClients[i], nowMs)
    if alive and nowMs - srv.wsClients[i].lastSeenMs > 90_000:
      alive = false
    if alive and nowMs - srv.wsClients[i].lastEventMs >= 250:
      srv.wsClients[i].lastEventMs = nowMs
      let wasSync = not srv.wsClients[i].hasCursor
      let node = eventsSince(srv.deps.home, srv.wsClients[i].cursor,
        srv.wsClients[i].hasCursor, srv.deps.today)
      srv.wsClients[i].cursor = node["cursor"].getInt()
      srv.wsClients[i].hasCursor = true
      if node["events"].len > 0:
        alive = wsSendFrame(srv.wsClients[i], wsOpText,
          $(%*{"type": "events", "events": node["events"],
               "cursor": srv.wsClients[i].cursor}))
      elif wasSync:
        # The first tick only syncs the cursor (like `/api/events`
        # without one returning just the tail position): say so, so
        # the client knows the next events frame is news, not replay.
        alive = wsSendFrame(srv.wsClients[i], wsOpText,
          $(%*{"type": "sync", "cursor": srv.wsClients[i].cursor}))
    if alive and nowMs - srv.wsClients[i].lastDirtyMs >= 5_000:
      srv.wsClients[i].lastDirtyMs = nowMs
      alive = wsSendFrame(srv.wsClients[i], wsOpText,
        $(%*{"type": "dirty"}))
    if alive and nowMs - srv.wsClients[i].lastPingMs >= 30_000:
      srv.wsClients[i].lastPingMs = nowMs
      alive = wsSendFrame(srv.wsClients[i], wsOpPing, "")
    if not alive:
      try:
        srv.wsClients[i].sock.close()
      except CatchableError:
        discard
      srv.wsClients.delete(i)
    dec i

proc bindDashboardListener*(srv: DashboardServer): Socket =
  ## The dashboard listener on `srv.host:srv.port`, bound and
  ## listening — factored out of `defaultServe` so a test can hold
  ## the same listener the loop serves on.
  result = newSocket()
  result.setSockOpt(OptReuseAddr, true)
  result.bindAddr(Port(srv.port), srv.host)
  result.listen()

proc defaultServe*(srv: var DashboardServer) =
  ## The accept loop over stdlib sockets. `selectRead` over the
  ## listener with a short timeout is the tick the WebSocket push
  ## clients ride (`wsTick`); HTTP requests are still served one
  ## at a time between ticks, exactly as before — a streaming turn
  ## pauses the push while it runs, the same posture the polls
  ## always had behind it.
  var listener = bindDashboardListener(srv)
  while true:
    var handles: seq[SocketHandle] = @[listener.getFd()]
    if selectRead(handles, 50) > 0:
      var client: Socket
      listener.accept(client)
      var keep = false
      try:
        keep = serveOne(srv, client, allowWs = true)
      except CatchableError:
        discard
      if not keep:
        try:
          client.close()
        except CatchableError:
          discard
    wsTick(srv, nowMonoMs())

proc prepareDashboard*(deps: DashboardDeps,
                       taken: PortTakenFn = nil): DashboardServer =
  ## Resolve host + base port from env and walk past busy ones. A nil
  ## probe binds for real on the resolved host; tests inject a stub so
  ## preparation never touches a socket.
  let host = bindHost(deps.env)
  let base = dashboardPort(deps.env)
  let probe =
    if taken.isNil:
      let h = host
      proc(port: int): bool = defaultPortTaken(port, h)
    else:
      taken
  DashboardServer(host: host, port: pickPort(base, probe), deps: deps)

proc runDashboardCmd*(srv: var DashboardServer,
                      reconcile: GatewayHook = nil,
                      shutdown: GatewayHook = nil,
                      serve: ServeFn = nil): int =
  ## Print the URL (plus the off-loopback warning `bindHost` leaves to
  ## the caller), reconcile gateways, serve forever, shut down cleanly.
  if srv.host notin ["127.0.0.1", "::1", "localhost"]:
    echo "warning: WAKU_DASHBOARD_HOST=" & srv.host & " — the dashboard has no " &
      "authentication and its SQL console runs arbitrary SQL. " &
      "Only do this behind something that authenticates."
  echo "Waku dashboard → http://localhost:" & $srv.port &
    "  (Ctrl-C to stop)"
  if not reconcile.isNil:
    reconcile()
  try:
    if serve.isNil:
      defaultServe(srv)
    else:
      serve(srv)
  except OSError as exc:
    stderr.writeLine(exc.msg)
    return 1
  finally:
    if not shutdown.isNil:
      shutdown()
  return 0

