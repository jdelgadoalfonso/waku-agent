## RFC 6455 WebSocket primitives, shared by the Discord gateway
## client and the dashboard's state-push server channel.
##
## One codec, two roles: a client masks every frame it sends and a
## server never does (section 5.1), so `masked` on the wire tells the
## directions apart and one encode/decode pair serves both —
## `encodeWsFrame` with an empty mask key writes the server shape,
## with a four-byte key the client shape.
##
## The server handshake needs the `Sec-WebSocket-Accept` digest,
## SHA-1 over the client's key plus the protocol GUID (section 4.2).
## `std/sha1` is deprecated in favour of an external `checksums`
## package, and rule 3 forbids the dependency for thirty lines of
## arithmetic, so the digest below is hand-rolled FIPS 180-1 — the
## same posture as the hand-rolled OTLP protobuf in `otelproto.nim`.
## `sha1Hex` exists for the test vectors; production code wants the
## raw twenty bytes `sha1Digest` hands back.

import std/base64

proc rotl32(x: uint32, n: int): uint32 =
  ## Rotate left within 32 bits (SHA-1's word mixer).
  (x shl n) or (x shr (32 - n))

proc sha1Digest*(data: string): string =
  ## The twenty raw digest bytes of `data` (FIPS 180-1).
  var h: array[5, uint32] = [0x67452301'u32, 0xEFCDAB89'u32,
    0x98BADCFE'u32, 0x10325476'u32, 0xC3D2E1F0'u32]
  let bitLen = uint64(data.len) * 8
  var msg = data
  msg.add '\x80'
  while msg.len mod 64 != 56:
    msg.add '\x00'
  for i in countdown(7, 0):
    msg.add char((bitLen shr (8 * i)) and 0xFF)
  var w: array[80, uint32]
  for chunkStart in countup(0, msg.len - 1, 64):
    for i in 0 ..< 16:
      let j = chunkStart + i * 4
      w[i] = (uint32(ord(msg[j])) shl 24) or
        (uint32(ord(msg[j + 1])) shl 16) or
        (uint32(ord(msg[j + 2])) shl 8) or uint32(ord(msg[j + 3]))
    for i in 16 ..< 80:
      w[i] = rotl32(w[i - 3] xor w[i - 8] xor w[i - 14] xor
        w[i - 16], 1)
    var (a, b, c, d, e) = (h[0], h[1], h[2], h[3], h[4])
    for i in 0 ..< 80:
      var f, k: uint32
      if i < 20:
        f = (b and c) or ((not b) and d)
        k = 0x5A827999'u32
      elif i < 40:
        f = b xor c xor d
        k = 0x6ED9EBA1'u32
      elif i < 60:
        f = (b and c) or (b and d) or (c and d)
        k = 0x8F1BBCDC'u32
      else:
        f = b xor c xor d
        k = 0xCA62C1D6'u32
      let tmp = rotl32(a, 5) + f + e + k + w[i]
      e = d
      d = c
      c = rotl32(b, 30)
      b = a
      a = tmp
    h[0] += a
    h[1] += b
    h[2] += c
    h[3] += d
    h[4] += e
  result = newString(20)
  var at = 0
  for word in h:
    for shift in countdown(3, 0):
      result[at] = char((word shr (8 * shift)) and 0xFF)
      inc at

proc sha1Hex*(data: string): string =
  ## The digest as lowercase hex — the FIPS test-vector shape.
  const digits = "0123456789abcdef"
  result = newStringOfCap(40)
  for byte in sha1Digest(data):
    let b = ord(byte)
    result.add digits[(b shr 4) and 0xF]
    result.add digits[b and 0xF]

const wsGuid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  ## The RFC 6455 section 1.3 constant every accept digest mixes in.

proc wsAcceptKey*(clientKey: string): string =
  ## `Sec-WebSocket-Accept` for a client's `Sec-WebSocket-Key`:
  ## base64(SHA-1(key + GUID)). The RFC's worked example — key
  ## "dGhlIHNhbXBsZSBub25jZQ==" answering "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
  ## — is pinned in `tests/test_ws.nim`.
  encode(sha1Digest(clientKey & wsGuid))

proc wsServerHandshake*(clientKey: string): string =
  ## The server's `101 Switching Protocols` reply to an upgrade
  ## request carrying `clientKey` as its `Sec-WebSocket-Key`.
  ## Refusing a bad key is the caller's handshake validation, not
  ## this string's business.
  "HTTP/1.1 101 Switching Protocols\r\n" &
    "Upgrade: websocket\r\n" &
    "Connection: Upgrade\r\n" &
    "Sec-WebSocket-Accept: " & wsAcceptKey(clientKey) & "\r\n\r\n"

# ── frames (RFC 6455 section 5) ───────────────────────────────────────

const
  wsOpContinuation* = 0x00 ## a fragment's tail
  wsOpText* = 0x01         ## UTF-8 text; the only data kind either peer sends
  wsOpBinary* = 0x02       ## raw bytes; neither peer here uses it
  wsOpClose* = 0x08        ## either side is closing
  wsOpPing* = 0x09         ## the liveness probe
  wsOpPong* = 0x0A         ## the answer; a ping's payload is echoed

type WsFrame* = object
  ## One decoded frame. `masked` is worth keeping: a client frame
  ## MUST be masked (RFC 6455 section 5.1) and a server frame never
  ## is, so the two directions are told apart by this bit alone.
  fin*: bool
  opcode*: int
  masked*: bool
  payload*: string

proc applyWsMask*(payload, maskKey: string): string =
  ## XOR the payload with the four-byte key, cycling (section 5.3).
  ## The operation is its own inverse, so this one proc both masks a
  ## client frame and unmasks a server one.
  if maskKey.len != 4:
    raise newException(ValueError, "websocket mask key must be 4 bytes")
  result = newString(payload.len)
  for i in 0 ..< payload.len:
    result[i] = char(ord(payload[i]) xor ord(maskKey[i mod 4]))

proc encodeWsFrame*(opcode: int, payload: string, maskKey = "", fin = true): string =
  ## One frame on the wire. An empty `maskKey` writes it unmasked
  ## (the server's shape); any four-byte key masks the payload,
  ## which is what a client must do.
  var head = opcode and 0x0F
  if fin:
    head = head or 0x80
  let length = payload.len
  var lengthBits = length
  if length > 65535:
    lengthBits = 127
  elif length > 125:
    lengthBits = 126
  result = newString(2)
  result[0] = char(head)
  result[1] = char(if maskKey.len > 0: lengthBits or 0x80 else: lengthBits)
  if lengthBits == 126:
    result.add char((length shr 8) and 0xFF)
    result.add char(length and 0xFF)
  elif lengthBits == 127:
    for i in countdown(7, 0):
      result.add char((length shr (8 * i)) and 0xFF)
  if maskKey.len > 0:
    result.add maskKey
    result.add applyWsMask(payload, maskKey)
  else:
    result.add payload

const wsMaxPayload* = 1_048_576
  ## The largest payload one frame may declare (NETBOUNDS): a peer
  ## announcing more is refused at the header, before its bytes are
  ## buffered or decoded. Every peer here (dashboard push, Discord
  ## gateway) sends far less; 1 MiB is headroom, not a target.

proc wsFrameSize*(raw: string): int =
  ## How many bytes the frame at the front of `raw` occupies, or `-1`
  ## while its header (or mask key) is still incomplete, or `-2` when
  ## the declared payload exceeds `wsMaxPayload` — the reader's cue
  ## to refuse the frame instead of buffering it forever. This is the
  ## one number the reader needs: it says whether to keep waiting.
  if raw.len < 2:
    return -1
  let second = ord(raw[1])
  let masked = (second and 0x80) != 0
  var length = uint64(second and 0x7F)
  var offset = 2
  if length == 126:
    if raw.len < 4:
      return -1
    length = uint64((ord(raw[2]) shl 8) or ord(raw[3]))
    offset = 4
  elif length == 127:
    if raw.len < 10:
      return -1
    # RFC 6455: the MSB of the 64-bit length MUST be 0. A set bit is
    # a length past any cap (and past a signed int), so refuse here.
    if ord(raw[2]) > 0x7F:
      return -2
    length = 0
    for i in 0 ..< 8:
      length = (length shl 8) or uint64(ord(raw[2 + i]))
    offset = 10
  if length > uint64(wsMaxPayload):
    return -2
  if masked:
    if raw.len < offset + 4:
      return -1
    offset += 4
  result = offset + int(length)

proc decodeWsFrame*(raw: string): WsFrame =
  ## The frame at the front of `raw`, unasked. Raises `ValueError`
  ## on a truncated frame: a caller that wants partial input asks
  ## `wsFrameSize` first, exactly like the reader does.
  let size = wsFrameSize(raw)
  if size == -2:
    raise newException(ValueError, "websocket frame too large")
  if size < 0 or raw.len < size:
    raise newException(ValueError, "truncated websocket frame")
  let head = ord(raw[0])
  result.fin = (head and 0x80) != 0
  result.opcode = head and 0x0F
  let second = ord(raw[1])
  result.masked = (second and 0x80) != 0
  var length = second and 0x7F
  var offset = 2
  if length == 126:
    length = (ord(raw[2]) shl 8) or ord(raw[3])
    offset = 4
  elif length == 127:
    length = 0
    for i in 0 ..< 8:
      length = (length shl 8) or ord(raw[2 + i])
    offset = 10
  var key = ""
  if result.masked:
    key = raw[offset ..< offset + 4]
    offset += 4
  result.payload = raw[offset ..< offset + length]
  if result.masked:
    result.payload = applyWsMask(result.payload, key)
