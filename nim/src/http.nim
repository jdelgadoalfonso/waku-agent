## HTTP transport — the network half of phase 3.
##
## Posts JSON and reads responses/SSE over HTTPS via `AsyncHttpClient`
## (the sync client buffers the whole body, which would defeat live text
## deltas). The procs below stay synchronous: one `waitFor` pump per call.
## Line splitting is transport-owned; chunk reassembly stays in `sse.nim`.
##
## URL convention (SDK-style bases, path appended per wire):
## OpenAI-compatible base like `https://api.openai.com/v1` + `/chat/completions`;
## Anthropic base like `https://api.anthropic.com` + `/v1/messages`.
## Tests run against a localhost stub (see `tests/test_http.nim`).
##
## This module also holds the port's ONE TLS helper (`tlsActive`,
## `tlsContext`, `newTlsHttpClient`, `newTlsAsyncHttpClient`), because it
## is the module that already owns an HTTP client and the transport is
## what TLS is for. It is conditional: see the section below.

import std/asyncdispatch
import std/httpclient
import std/json
import std/net
import std/strutils

import ./loop
import ./sse
import ./wire

type
  WireKind* = enum
    wkOpenAi, wkAnthropic

  Transport* = object
    baseUrl*: string
    apiKey*: string
    wire*: WireKind

# ── live TLS, conditional on `-d:wakuTls` ─────────────────────────────

proc tlsActive*(): bool =
  ## Whether THIS build can open a TLS socket. The whole conditional
  ## lives in the two `defined()` tests below: a port that asked the
  ## user to flip a runtime flag would have to carry a "can I do
  ## anything today?" path anyway, and this way the default build
  ## contains no TLS code at all.
  ##
  ## Two switches, and BOTH are needed. `-d:ssl` is the compiler's own:
  ## it links the system libssl and is what `std/httpclient`'s guard
  ## checks, so without it every `https://` request raises
  ## `HttpRequestError("SSL support is not available…")` before it
  ## connects. `-d:wakuTls` is this port's, and it is what says a
  ## developer meant it. A build with only the second one degrades to
  ## the default rather than compiling something half-encrypted.
  ##
  ## No new package: `std/net` plus `wrappers/openssl` are stdlib, and
  ## libssl is the system's, so rule 3 is intact.
  when defined(wakuTls) and defined(ssl): true
  else: false

when defined(wakuTls) and defined(ssl):
  var tlsCtx: SslContext
    ## The process-wide context, built on first use. One, not one per
    ## request: an `SslContext` carries a session cache and a cipher
    ## setup, so a fresh one per call would re-read the trust store on
    ## every request. Only exists in a build that can use it, so the
    ## default build carries no TLS state at all.

proc tlsContext*(): SslContext =
  ## The one TLS context, or `nil` in a build without the flag. Nil is
  ## the honest answer rather than a stub: with no TLS in the build
  ## there is no context to hand out, which is why the constructors
  ## below make the call this module always made instead of passing
  ## nothing to a parameter that does not exist in that build.
  ##
  ## `CVerifyPeer` is the point: the certificate chain is checked
  ## against the system trust store, and `newContext` raises rather than
  ## handing back a context with nothing to verify against. Nothing here
  ## ever asks for `CVerifyNone` — an unverified gateway dial would put
  ## the bot token in front of whoever answered.
  when defined(wakuTls) and defined(ssl):
    if tlsCtx.isNil:
      tlsCtx = newContext(verifyMode = CVerifyPeer)
    return tlsCtx
  else:
    return nil

proc newTlsHttpClient*(timeout = -1, maxRedirects = 5): HttpClient =
  ## A blocking client that carries the TLS context, or exactly the
  ## client this module built before this existed when there is no
  ## context to carry. Every live REST call in the port goes through
  ## here or `newTlsAsyncHttpClient`; building a client any other way is
  ## a context-less one, which `tests/test_tls.nim` fails on.
  ##
  ## The two branches are NOT the same line: without `-d:ssl`,
  ## `std/httpclient` declares its own private `SslContext` (a stub
  ## `ref object`, since there is no TLS to hand out) and would not
  ## accept a `std/net` one. So the default branch is literally the call
  ## this module always made, which is what makes "the default build is
  ## unchanged" checkable by reading rather than by testing.
  when defined(wakuTls) and defined(ssl):
    newHttpClient(timeout = timeout, sslContext = tlsContext(),
      maxRedirects = maxRedirects)
  else:
    newHttpClient(timeout = timeout, maxRedirects = maxRedirects)

proc newTlsAsyncHttpClient*(maxRedirects = 5): AsyncHttpClient =
  ## The streaming twin: same one-context rule, same default-build
  ## behaviour. Separate because the two constructors differ (this one
  ## has no timeout and returns a `FutureStream` body), and one helper
  ## per shape is still one place to change. `maxRedirects` rides
  ## along since NETBOUNDS: the capped fetch must be able to ask for
  ## a single hop and revalidate any redirect itself, hop by hop.
  when defined(wakuTls) and defined(ssl):
    newAsyncHttpClient(sslContext = tlsContext(),
      maxRedirects = maxRedirects)
  else:
    newAsyncHttpClient(maxRedirects = maxRedirects)

# ── NETBOUNDS: scheme first, then clients, capped streaming reads ────
#
# The one factory seam every inventoried fetch path in this slice
# adopts (Transport above, search/gitlab/whatsapp live adapters):
# the scheme is validated BEFORE any credential header is built or
# any client exists, the client is closed in a bare `finally` on
# every path, and bodies are read chunk by chunk with an abort at
# the cap — never materialised whole and truncated after the fact.

const httpBodyCap* = 4_000_000
  ## Ceiling for one non-streaming response body (LLM JSON, error
  ## bodies). Streaming SSE is line-capped instead (see pumpLines):
  ## a generation may run long, but one line may not.

proc validHttpScheme*(url: string): bool =
  ## True only for `http://` / `https://` (either case).
  if url.len >= 7 and url[0 ..< 7].toLowerAscii() == "http://":
    return true
  if url.len >= 8 and url[0 ..< 8].toLowerAscii() == "https://":
    return true
  false

proc requireHttpScheme*(url: string) =
  ## Refuse before credentials or dials: NETBOUNDS found live paths
  ## attaching an API key/token header and dialling whatever scheme
  ## the URL named (a `gopher://` base received the bearer token).
  ## The message names the rule, never the URL (it may carry
  ## userinfo credentials of its own).
  if not validHttpScheme(url):
    raise newException(ValueError,
      "refused: only http:// and https:// URLs are fetched")

proc newBoundedHttpClient*(url: string, timeoutMs = -1,
    maxRedirects = 5): HttpClient =
  ## The sync factory seam: scheme validated first, then timeout and
  ## redirect budget on the one TLS helper. Callers that need a
  ## streaming capped read use `cappedFetch` below instead.
  requireHttpScheme(url)
  newTlsHttpClient(timeout = timeoutMs, maxRedirects = maxRedirects)

proc readBodyCapped*(stream: FutureStream[string],
    cap: int): Future[(string, bool)] {.async.} =
  ## Read a response body stream chunk by chunk, aborting the moment
  ## the cap is crossed: `(text, truncated)` with `text` at most
  ## `cap` bytes. The caller closes the client, which is what stops
  ## the sender; nothing past the cap is ever buffered.
  var acc = ""
  let limit = max(cap, 0)
  while true:
    let (ok, chunk) = await stream.read()
    if not ok:
      break
    if acc.len + chunk.len > limit:
      let keep = limit - acc.len
      if keep > 0:
        acc.add(chunk[0 ..< keep])
      return (acc, true)
    acc.add(chunk)
  return (acc, false)

type HttpFetchResult* = object
  ## One capped round trip: status, status line, headers (wire order)
  ## and at most `cap` body bytes, with `truncated` when the sender
  ## had more. `text` is "" when `wantBody` was false.
  status*: int
  statusLine*: string
  headers*: seq[tuple[name, value: string]]
  text*: string
  truncated*: bool

proc methodOf(meth: string): HttpMethod =
  case meth.toUpperAscii()
  of "POST": HttpPost
  of "PUT": HttpPut
  of "DELETE": HttpDelete
  of "HEAD": HttpHead
  of "PATCH": HttpPatch
  else: HttpGet

proc cappedFetchAsync(url, meth, body: string, headers: HttpHeaders,
    cap, maxRedirects: int, wantBody: bool): Future[HttpFetchResult] {.async.} =
  requireHttpScheme(url)
  var client = newTlsAsyncHttpClient(maxRedirects = maxRedirects)
  try:
    let resp = await client.request(url, methodOf(meth), body, headers)
    result.statusLine = resp.status
    try:
      result.status = parseInt(resp.status.split(' ')[0])
    except ValueError:
      result.status = 0
    for k, v in resp.headers.pairs:
      result.headers.add((k, v))
    if wantBody:
      let (text, truncated) = await readBodyCapped(resp.bodyStream, cap)
      result.text = text
      result.truncated = truncated
  finally:
    client.close()

proc cappedFetch*(url, meth, body: string, headers: HttpHeaders,
    cap = httpBodyCap, timeoutMs = 20_000, maxRedirects = 0,
    wantBody = true): HttpFetchResult =
  ## One synchronous capped round trip over the async client (the
  ## sync client buffers the whole body before any cap can run, so
  ## it cannot be the streaming seam). Scheme first; `timeoutMs` is
  ## raced against the whole exchange (connect, headers, body) and
  ## raises `TimeoutError`; the client is closed in a bare `finally`
  ## inside the async leg on success, error and truncation alike.
  ## Transport failures propagate like `std/httpclient`'s — callers
  ## that must return a status (whatsapp) keep that contract.
  requireHttpScheme(url)
  let fut = cappedFetchAsync(url, meth, body, headers, cap,
    maxRedirects, wantBody)
  if timeoutMs <= 0:
    return waitFor(fut)
  if fut.finished:
    if fut.failed:
      raise fut.error
    return fut.read()
  let done = waitFor(fut.withTimeout(timeoutMs))
  if not done:
    raise newException(TimeoutError,
      "timed out after " & $timeoutMs & "ms")
  result = fut.read()

proc redirectLocation(r: HttpFetchResult): string =
  ## The `Location` of a redirect answer, first one, stripped.
  ## Header names are case-insensitive on the wire and on arrival
  ## stdlib preserves the sender's casing, so the compare lowers.
  for (k, v) in r.headers:
    if k.toLowerAscii() == "location":
      return v.strip()
  return ""

proc originKey(url: string): string =
  ## `scheme://host[:port]`, lowercased — the same-origin triple the
  ## redirect walk compares against, mirroring stdlib's own
  ## `sameOrigin` (scheme, host and port must all match).
  let se = url.find("://")
  if se < 0:
    return url.toLowerAscii()
  var rest = url[se + 3 .. ^1]
  for stop in ['/', '?', '#']:
    let i = rest.find(stop)
    if i >= 0:
      rest = rest[0 ..< i]
  result = url[0 ..< se].toLowerAscii() & "://" & rest.toLowerAscii()

proc resolveRedirect(base, loc: string): string =
  ## One `Location` resolved against the URL that produced it.
  ## Absolute values ride verbatim — `cappedFetchFollow` validates
  ## the scheme right after, so a `gopher://` target is refused
  ## there, never dialed. Protocol-relative inherits the base
  ## scheme; root-relative replaces the path; anything else joins
  ## the base directory (one `../` pops one segment). Fragments
  ## never leave the client.
  var l = loc.strip()
  let frag = l.find('#')
  if frag >= 0:
    l = l[0 ..< frag]
  if validHttpScheme(l) or "://" in l:
    return l
  let se = base.find("://")
  let scheme = base[0 ..< se]
  if l.startsWith("//"):
    return scheme & ":" & l
  let pathStart = base.find('/', se + 3)
  let origin = if pathStart >= 0: base[0 ..< pathStart] else: base
  if l.startsWith("/"):
    return origin & l
  var dir = base
  for stop in ['?', '#']:
    let i = dir.find(stop)
    if i >= 0:
      dir = dir[0 ..< i]
  let lastSlash = dir.rfind('/')
  dir = if lastSlash >= se + 3: dir[0 ..< lastSlash + 1]
        else: origin & "/"
  while l.startsWith("../"):
    let cut = dir[0 ..< max(dir.len - 1, 0)].rfind('/')
    if cut > se + 2:
      dir = dir[0 ..< cut + 1]
    l = l[3 .. ^1]
  while l.startsWith("./"):
    l = l[2 .. ^1]
  result = dir & l

proc cappedFetchFollow*(url, meth, body: string, headers: HttpHeaders,
    cap = httpBodyCap, timeoutMs = 20_000,
    maxRedirects = 5): HttpFetchResult =
  ## `cappedFetch` with a validated redirect walk: the seams whose
  ## benign traffic legitimately redirects (skill-install fetch —
  ## Python `urlopen` parity; the dashboard catalog fetch) adopt
  ## this instead of the single-hop shape slice B's credential
  ## POSTs took. Every hop re-runs `requireHttpScheme` BEFORE it
  ## is dialed (a redirect to `gopher://` is refused, never
  ## dialed — the stdlib client's own following does not check),
  ## every hop's body is read capped-and-streaming by the single-
  ## hop `cappedFetch` underneath, and crossing to a new origin
  ## strips `Authorization`/`Cookie` (the stdlib rule, latched
  ## against the FIRST url). Method follows stdlib: 301/302/303
  ## rewrite anything but GET/HEAD to a bodiless GET; 307/308 ride
  ## verbatim. An exhausted or location-less chain returns the
  ## last 3xx answer, exactly as the stdlib client did.
  requireHttpScheme(url)
  var hdrs = newHttpHeaders()
  if not headers.isNil:
    for (k, v) in headers.pairs:
      hdrs.add(k, v)
  let firstOrigin = originKey(url)
  var curUrl = url
  var curMeth = meth
  var curBody = body
  var hops = 0
  while true:
    let r = cappedFetch(curUrl, curMeth, curBody, hdrs, cap = cap,
      timeoutMs = timeoutMs, maxRedirects = 0)
    if r.status notin [301, 302, 303, 307, 308] or hops >= maxRedirects:
      return r
    let loc = redirectLocation(r)
    if loc.len == 0:
      return r
    let next = resolveRedirect(curUrl, loc)
    requireHttpScheme(next)
    if originKey(next) != firstOrigin:
      hdrs.del("Authorization")
      hdrs.del("Cookie")
    if r.status in [301, 302, 303] and
        curMeth.toUpperAscii() notin ["GET", "HEAD"]:
      curMeth = "GET"
      curBody = ""
      hdrs.del("Content-Length")
      hdrs.del("Content-Type")
      hdrs.del("Transfer-Encoding")
    curUrl = next
    inc hops

proc openAiHeaders(t: Transport): HttpHeaders =
  newHttpHeaders([("Content-Type", "application/json"),
                  ("Authorization", "Bearer " & t.apiKey)])

proc anthropicHeaders(t: Transport): HttpHeaders =
  newHttpHeaders([("Content-Type", "application/json"),
                  ("x-api-key", t.apiKey),
                  ("anthropic-version", "2023-06-01")])

proc statusCode(status: string): int =
  ## `"401 Unauthorized"` -> 401.
  try: parseInt(status.split(' ')[0])
  except ValueError: 0

proc refusedMessage(wire: WireKind, body: string): string =
  ## Best-effort human sentence from an error body, else raw text.
  ## Truncated to 200 chars (deviation: Python shows the full `str(exc)`;
  ## a bounded message cannot flood a chat turn).
  try:
    let parsed = parseJson(body)
    let err = parsed.jget("error")
    if err.kind == JObject:
      let msg = err.jget("message").getStr()
      if msg.len > 0:
        return msg
    elif err.kind == JString and err.getStr().len > 0:
      return err.getStr()
  except JsonParsingError:
    discard
  return body.strip()[0 ..< min(200, body.strip().len)]

proc raiseRefused(wire: WireKind, status, body: string) {.noReturn.} =
  var e: ref LlmRefused
  new(e)
  e.statusCode = statusCode(status)
  e.msg = refusedMessage(wire, body)
  raise e

proc pumpLines(fs: FutureStream[string],
               onLine: proc(line: string) {.closure.}) {.async.} =
  ## Buffer socket chunks, emit `\n`-terminated lines (SSE framing).
  var buf = ""
  while true:
    let (ok, chunk) = await fs.read()
    if not ok:
      break
    buf.add(chunk)
    if buf.len > httpBodyCap:
      # NETBOUNDS: an endless line is an endless buffer. SSE lines
      # are small by construction; one past the cap is a hostile or
      # broken peer, and the transport's caller closes the client.
      raise newException(ValueError,
        "response line exceeds the " & $httpBodyCap & " byte cap")
    var start = 0
    for i in 0 ..< buf.len:
      if buf[i] == '\n':
        onLine(buf[start ..< i].strip())
        start = i + 1
    if start > 0:
      buf = buf[start .. ^1]
  if buf.strip().len > 0:
    onLine(buf.strip())

proc openAiPayload(req: JsonNode, stream: bool): JsonNode =
  ## The loop's Anthropic-shape request -> chat.completions kwargs.
  var kwargs = toOpenAi(req["model"].getStr(), req["messages"],
    req["max_tokens"].getInt(), req.jget("system").getStr(),
    req.jget("tools"))
  # Caller-asked reasoning control (the skill-graph draft turns it
  # off so a reasoning model emits text instead of thinking to the
  # cap) forwards untouched; absent, the payload is byte-identical.
  if req.hasKey("reasoning"):
    kwargs["reasoning"] = req["reasoning"]
  if stream:
    kwargs["stream"] = %true
    kwargs["stream_options"] = %*{"include_usage": true}
  return kwargs

proc anthropicPayload(req: JsonNode, stream: bool): JsonNode =
  ## The loop's request is already Anthropic-shaped; pass through with the
  ## input tool schemas and the stream flag. A toolless request carries
  ## no `tools` key, so only an array iterates — the payload still emits
  ## `"tools": []`, byte-identical to every request that already worked.
  var tools = newJArray()
  let src = req.jget("tools")
  if src.kind == JArray:
    for t in src:
      tools.add(%*{"name": t["name"].getStr(),
        "description": t["description"].getStr(),
        "input_schema": t["input_schema"]})
  result = %*{"model": req["model"].getStr(), "system": req["system"].getStr(),
    "messages": req["messages"], "max_tokens": req["max_tokens"].getInt(),
    "tools": tools, "stream": stream}

proc anthropicAssembled(resp: JsonNode): JsonNode =
  ## A `/v1/messages` response (blocks already loop-shaped) -> assembled.
  let usage = resp.jget("usage")
  result = %*{"stop_reason": resp.jget("stop_reason").getStr("end_turn"),
    "content": resp.jget("content")}
  var usev = %*{"in": 0, "out": 0}
  if usage.kind == JObject:
    if usage.hasKey("input_tokens"):
      usev["in"] = usage["input_tokens"]
    if usage.hasKey("output_tokens"):
      usev["out"] = usage["output_tokens"]
  result["usage"] = usev

proc postJson(t: Transport, path: string, payload: JsonNode): Future[(AsyncHttpClient, AsyncResponse)] {.async.} =
  # NETBOUNDS order: scheme BEFORE the credential headers are built
  # and before any client exists to dial with them. A failed request
  # closes the client here, so the caller owns a client only once a
  # response exists to close in its own finally.
  requireHttpScheme(t.baseUrl)
  let client = newTlsAsyncHttpClient()
  try:
    let headers = if t.wire == wkOpenAi: t.openAiHeaders()
                  else: t.anthropicHeaders()
    let resp = await client.request(t.baseUrl & path, HttpPost, $payload, headers)
    return (client, resp)
  except CatchableError:
    client.close()
    raise

proc fetch(t: Transport, path: string, payload: JsonNode): tuple[status, body: string] =
  ## One POST: status+body with the client CLOSED again (a fresh client
  ## per call keeps connections from leaking across a long-lived loop).
  ## The bare finally closes on every path — a body read that raises
  ## used to skip the close and leak the socket. The body is read
  ## capped-and-streaming; past `httpBodyCap` is a refusal, not a
  ## whole-body buffer.
  let (client, resp) = waitFor postJson(t, path, payload)
  try:
    result.status = resp.status
    let (body, truncated) = waitFor readBodyCapped(resp.bodyStream,
      httpBodyCap)
    if truncated:
      raise newException(ValueError,
        "response body exceeds the " & $httpBodyCap & " byte cap")
    result.body = body
  finally:
    client.close()

proc createRemote*(t: Transport, req: JsonNode): JsonNode =
  ## One non-streaming turn leg. OpenAI wire retries once with the legacy
  ## `max_tokens` key when the error is about that parameter (see wire).
  if t.wire == wkOpenAi:
    var kwargs = openAiPayload(req, false)
    for attempt in 0 .. 1:
      let (status, body) = fetch(t, "/chat/completions", kwargs)
      if status.startsWith("2"):
        return fromOpenAi(req["model"].getStr(), parseJson(body))
      if attempt == 0 and shouldRetryWithMaxTokens(body):
        kwargs = withMaxTokensKey(kwargs)
        continue
      raiseRefused(t.wire, status, body)
  else:
    let (status, body) = fetch(t, "/v1/messages", anthropicPayload(req, false))
    if status.startsWith("2"):
      return anthropicAssembled(parseJson(body))
    raiseRefused(t.wire, status, body)

proc streamRemote*(t: Transport, req: JsonNode, onText: TextFn): JsonNode =
  ## One streaming turn leg: pump SSE lines into the wire's accumulator.
  ## Transport hiccups propagate (the loop decides fallback); refusals
  ## (4xx) propagate as `LlmRefused` for the loop's no-retry rule.
  if t.wire == wkOpenAi:
    var st: OpenAiSse
    var done = false
    proc onLine(line: string) =
      if not line.startsWith("data: ") or done:
        return
      let payload = line[6 .. ^1]
      if payload == "[DONE]":
        done = true
        return
      for d in feedOpenAi(st, parseJson(payload)):
        onText(d)
    let (client, resp) = waitFor postJson(t, "/chat/completions",
                                        openAiPayload(req, true))
    if not resp.status.startsWith("2"):
      var body = ""
      try:
        body = (waitFor readBodyCapped(resp.bodyStream,
          httpBodyCap))[0]
      finally:
        client.close()
      raiseRefused(t.wire, resp.status, body)
    try:
      waitFor pumpLines(resp.bodyStream, onLine)
    finally:
      client.close()
    return finalOpenAi(st)
  else:
    var st: AnthropicSse
    proc onLine(line: string) =
      if not line.startsWith("data: "):
        return
      for d in feedAnthropic(st, parseJson(line[6 .. ^1])):
        onText(d)
    let (client, resp) = waitFor postJson(t, "/v1/messages",
                                        anthropicPayload(req, true))
    if not resp.status.startsWith("2"):
      var body = ""
      try:
        body = (waitFor readBodyCapped(resp.bodyStream,
          httpBodyCap))[0]
      finally:
        client.close()
      raiseRefused(t.wire, resp.status, body)
    try:
      waitFor pumpLines(resp.bodyStream, onLine)
    finally:
      client.close()
    return finalAnthropic(st)

proc toLlmClient*(t: Transport): LlmClient =
  ## Wire the transport into the loop seam.
  let tt = t
  LlmClient(
    create: proc(req: JsonNode): JsonNode = createRemote(tt, req),
    stream: proc(req: JsonNode, onText: TextFn): JsonNode =
      streamRemote(tt, req, onText))
