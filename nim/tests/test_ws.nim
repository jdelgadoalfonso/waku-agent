## RFC 6455 primitives for the dashboard push channel (`src/ws.nim`).
##
## Pins the hand-rolled SHA-1 (FIPS 180-1 vectors), the server
## `Sec-WebSocket-Accept` digest (the RFC 6455 section 1.3 worked
## example), and the frame codec both directions: server frames are
## unmasked, client frames are masked (section 5.7 examples), length
## coding at the 125/126 and 65535/65536 boundaries, and the size
## probe the incremental reader asks before decoding. Offline, no
## sockets: bytes in, bytes out.

import std/[base64, strutils, unittest]
import ../src/ws

suite "sha1Digest":
  test "the empty string":
    check sha1Hex("") == "da39a3ee5e6b4b0d3255bfef95601890afd80709"

  test "abc":
    check sha1Hex("abc") == "a9993e364706816aba3e25717850c26c9cd0d89d"

  test "the 56-byte FIPS vector (padding spills into a second block)":
    check sha1Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
      "84983e441c3bd26ebaae4aa1f95129e5e54670f1"

suite "server handshake":
  test "the RFC 6455 accept vector":
    check wsAcceptKey("dGhlIHNhbXBsZSBub25jZQ==") ==
      "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="

  test "the 101 reply carries the digest and ends the headers":
    let reply = wsServerHandshake("dGhlIHNhbXBsZSBub25jZQ==")
    check reply.startsWith("HTTP/1.1 101 Switching Protocols\r\n")
    check "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n" in reply
    check reply.endsWith("\r\n\r\n")

suite "frames":
  test "a server text frame is unmasked (RFC 6455 section 5.7)":
    check encodeWsFrame(wsOpText, "Hello") ==
      "\x81\x05Hello"

  test "a client text frame is masked (RFC 6455 section 5.7)":
    check encodeWsFrame(wsOpText, "Hello", "\x37\xfa\x21\x3d") ==
      "\x81\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58"

  test "decode unmasks a client frame and reports its direction":
    let frame = decodeWsFrame("\x81\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58")
    check frame.fin
    check frame.opcode == wsOpText
    check frame.masked
    check frame.payload == "Hello"

  test "decode reads a server frame as unmasked":
    let frame = decodeWsFrame(encodeWsFrame(wsOpText, "push"))
    check not frame.masked
    check frame.payload == "push"

  test "the mask is its own inverse and refuses a bad key":
    let masked = applyWsMask("payload", "key!")
    check applyWsMask(masked, "key!") == "payload"
    expect(ValueError):
      discard applyWsMask("payload", "short")

  test "length coding at the 125/126 and 65535/65536 boundaries":
    for n in [125, 126, 65535, 65536]:
      let payload = repeat("a", n)
      let wire = encodeWsFrame(wsOpText, payload)
      check wsFrameSize(wire) == wire.len
      check decodeWsFrame(wire).payload == payload

  test "the size probe waits for an incomplete header":
    check wsFrameSize("") == -1
    check wsFrameSize("\x81") == -1
    check wsFrameSize("\x81\x85\x37\xfa") == -1
    check wsFrameSize(encodeWsFrame(wsOpText, "Hello")) == 7

  test "control opcodes round-trip":
    for op in [wsOpClose, wsOpPing, wsOpPong]:
      let frame = decodeWsFrame(encodeWsFrame(op, ""))
      check frame.opcode == op
      check frame.payload == ""

  test "decode refuses a truncated frame":
    expect(ValueError):
      discard decodeWsFrame("\x81\x05Hel")
