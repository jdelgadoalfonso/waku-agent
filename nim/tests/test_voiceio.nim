## Phase 7d1 tests: the three external engines behind the voice seams.
##
## 7c pinned the voice gateway with the audio left out. 7d1 fills in the
## three engines the single stdlib binary cannot ship — faster-whisper
## (a 74MB model), a neural mouth and a sound device — as EXTERNAL
## COMMANDS, which is the same honest posture the rest of the port takes
## towards things it will not vendor.
##
## So this file pins bytes and contracts, not audio: the s16le decode
## and the WAV writer against Python's own output (`struct` and the
## `wave` module), the recorder spool (pending / read / drain, which is
## what keeps the wake scanner from transcribing Waku's own tail), and
## the argv the ears and the mouth are called with. No microphone, no
## process: the recorder and the engines travel through `MicStarter` and
## `RunCommandFn`, and the one real thing a test touches is a spool file
## in the temp dir, which is where the audio would have been.
##
## Phase 7d2 adds one line to all of that: the message a failed engine
## raises goes through `safeException`, so a credential the engine
## echoed back comes out as `***` instead of a live token in a terminal
## log and a crash report.

import std/os
import std/osproc
import std/strtabs
import std/strutils
import std/times
import std/unittest

import ../src/voice
import ../src/voiceio

const
  goldenWav = "524946462c00000057415645666d74201000000001000100803e00" &
    "00007d00000200100064617461080000000000004000c0ff7f"
    ## `wave.open(...)` in Python, 16kHz mono 16-bit, four samples
    ## `0, 16384, -16384, 32767` → 52 bytes. Byte-for-byte, so a
    ## recorder that reads the file sees what Whisper expects.

proc fourFrames(): seq[float32] =
  ## The frames whose ENCODED bytes are the golden: 0 → 0x0000,
  ## 0.5 → 0x4000, -0.5 → 0xC000, 1.0 → 0x7FFF. All exactly
  ## representable in float32, which is why the pins compare with `==`
  ## instead of a tolerance. (Decoded back, 0x7FFF reads 0.999969482421875:
  ## the s16le scale is asymmetric, so 1.0 has no exact round trip.)
  @[0.0f32, 0.5f32, -0.5f32, 1.0f32]

const quietFull = 32767.0f32 / 32768.0f32
  ## What 0x7FFF decodes to: the loudest sample s16le can carry.

proc leAt(s: string, at, width: int): int =
  ## A little-endian integer read straight out of the header bytes, so a
  ## size pin checks the bytes a recorder would see.
  result = 0
  for i in 0 ..< width:
    result = result or (int(byte(s[at + i])) shl (i * 8))

proc unhex(hex: string): string =
  ## The golden as bytes: a hex pin is readable in a diff, a byte string
  ## with escapes is not.
  for i in 0 ..< hex.len div 2:
    result.add(char(parseHexInt(hex[i * 2 .. i * 2 + 1])))

proc spool(): string =
  ## A spool file the test owns, in the temp dir (the same place the
  ## live adapter writes), removed when the test ends.
  result = getTempDir() / ("waku-voiceio-test-" & $getCurrentProcessId() &
    "-" & $epochTime() & ".s16")
  removeFile(result)

proc writeRaw(path: string, values: seq[int16]) =
  var raw = newString(values.len * 2)
  for i, v in values:
    let u = cast[uint16](v)
    raw[i * 2] = char(u and 0xFF)
    raw[i * 2 + 1] = char((u shr 8) and 0xFF)
  writeFile(path, raw)

proc appendRaw(path: string, values: seq[int16]) =
  ## Append, the way a recorder writing into an open file does.
  var raw = newString(values.len * 2)
  for i, v in values:
    let u = cast[uint16](v)
    raw[i * 2] = char(u and 0xFF)
    raw[i * 2 + 1] = char((u shr 8) and 0xFF)
  var existing = ""
  if fileExists(path):
    existing = readFile(path)
  writeFile(path, existing & raw)

# ── the s16le bytes ───────────────────────────────────────────────────

suite "phase 7d1 pcm16":
  test "decodes little-endian samples exactly like Python's struct":
    var carry = ""
    let decoded = decodePcm16(unhex(goldenWav)[44 .. ^1], carry)
    check decoded.len == 4
    check decoded[0] == 0.0f32
    check decoded[1] == 0.5f32       # 16384 / 32768
    check decoded[2] == -0.5f32      # -16384 / 32768
    check decoded[3] == quietFull    # 32767 / 32768
    check carry.len == 0
    # the other direction writes the same four samples
    check pcm16Bytes(fourFrames()) == unhex(goldenWav)[44 .. ^1]

  test "an odd trailing byte waits for its other half":
    let raw = pcm16Bytes(fourFrames())
    var carry = ""
    # 5 bytes: two whole samples plus the first half of the third
    let first = decodePcm16(raw[0 .. 4], carry)
    check first.len == 2
    check first[1] == 0.5f32
    check carry.len == 1
    # the remaining 3 bytes plus the carried one are two whole samples
    let second = decodePcm16(raw[5 .. ^1], carry)
    check second.len == 2
    check carry.len == 0
    check second[0] == -0.5f32
    check second[1] == quietFull

  test "an empty chunk decodes to nothing and keeps the carry":
    var carry = "x"
    check decodePcm16("", carry).len == 0
    check carry == "x"

  test "encoding clips outside [-1, 1], like a sound card does":
    let raw = pcm16Bytes(@[-2.0f32, 2.0f32, 1.0f32, -1.0f32])
    var carry = ""
    let back = decodePcm16(raw, carry)
    check back[0] == -1.0f32
    check back[1] == quietFull
    check back[2] == quietFull
    check back[3] == -1.0f32

# ── the WAV writer ────────────────────────────────────────────────────

suite "phase 7d1 wav":
  test "the header and the samples are Python's byte for byte":
    check encodeWav(fourFrames()) == unhex(goldenWav)

  test "no audio is a valid 44-byte header with a zero data chunk":
    let empty = encodeWav(@[])
    check empty.len == 44
    check empty[0 .. 3] == "RIFF"
    check empty[36 .. 39] == "data"
    check leAt(empty, 40, 4) == 0
    check leAt(empty, 4, 4) == 36  # the RIFF size excludes the 8 bytes
                                 # of the data chunk's own header
  test "the sample rate and width ride in the header":
    let wav = encodeWav(@[0.0f32, 0.0f32], 8000)
    check leAt(wav, 24, 4) == 8000
    check leAt(wav, 28, 4) == 16000  # 8000 * 2 bytes
    check leAt(wav, 34, 2) == 16    # bits per sample
    check leAt(wav, 20, 2) == 1     # PCM, not float

# ── the command contract ──────────────────────────────────────────────

suite "phase 7d1 external engines":
  test "a command is whitespace-split argv":
    check splitCommand("arecord -q -f S16_LE -r 16000 -c 1 -t raw") ==
      @["arecord", "-q", "-f", "S16_LE", "-r", "16000", "-c", "1",
        "-t", "raw"]
    check splitCommand("   say -v Daniel  ") == @["say", "-v", "Daniel"]
    check splitCommand("").len == 0

  test "the ears get the wav path as their last argument":
    var seenArgv: seq[string] = @[]
    var seenStdin = "untouched"
    let run: RunCommandFn =
      proc(argv: seq[string], stdin: string,
        env: StringTableRef): (int, string) {.closure.} =
        seenArgv = argv
        seenStdin = stdin
        return (0, "  what is on today \n")
    let heard = externalStt(run, "whisper-cli -m model.bin", "/tmp/a.wav")
    check seenArgv == @["whisper-cli", "-m", "model.bin", "/tmp/a.wav"]
    check seenStdin == ""     # the ears read the file, not stdin
    check heard == "what is on today"

  test "a failing engine raises naming the command and its stderr":
    let run: RunCommandFn =
      proc(argv: seq[string], stdin: string,
        env: StringTableRef): (int, string) {.closure.} =
        return (1, "whisper-cli: cannot open model.bin")
    try:
      discard externalStt(run, "whisper-cli -m model.bin", "/tmp/a.wav")
      assert false, "must raise"
    except CatchableError as exc:
      check "whisper-cli" in exc.msg
      check "cannot open model.bin" in exc.msg

  test "the mouth gets the text on stdin and reports the outcome":
    var seenArgv: seq[string] = @[]
    var seenStdin = ""
    let run: RunCommandFn =
      proc(argv: seq[string], stdin: string,
        env: StringTableRef): (int, string) {.closure.} =
        seenArgv = argv
        seenStdin = stdin
        return (0, "")
    check externalTts(run, "say -v Daniel", "Here is your day.")
    check seenArgv == @["say", "-v", "Daniel"]
    check seenStdin == "Here is your day."
    let broken: RunCommandFn =
      proc(argv: seq[string], stdin: string,
        env: StringTableRef): (int, string) {.closure.} =
        return (1, "espeak: no such voice")
    check not externalTts(broken, "say -v Daniel", "hi")

  test "an unwired engine says so instead of pretending":
    for command in ["", "   "]:
      let run: RunCommandFn =
        proc(argv: seq[string], stdin: string,
        env: StringTableRef): (int, string) {.closure.} =
          return (0, "never")
      try:
        discard externalStt(run, command, "/tmp/a.wav")
        assert false, "must raise"
      except CatchableError as exc:
        check "WAKU_STT_COMMAND" in exc.msg
      check not externalTts(run, command, "hi")
    let noStarter: MicStarter = nil
    try:
      discard externalMic(noStarter, "arecord -q")
      assert false, "must raise"
    except CatchableError as exc:
      check "WAKU_MIC_COMMAND" in exc.msg
    let declining: MicStarter =
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} = nil
    try:
      discard externalMic(declining, "arecord -q")
      assert false, "must raise"
    except CatchableError as exc:
      check "WAKU_MIC_COMMAND" in exc.msg

# ── the failure a terminal gets to read ───────────────────────────────

suite "phase 7d2 engine failure":
  test "a credential the engine echoed is redacted":
    # A credential reaches an engine INSIDE WAKU_STT_COMMAND, the way a
    # CLI takes one: `HF_TOKEN=… whisper-cli`. Engines quote their argv
    # back on stderr, so an unredacted failure line writes a live token
    # into a terminal log and a crash report.
    let secret = "fake-token-9f3a71"
    let msg = engineFailure("HF_TOKEN=" & secret & " whisper-cli -m model.bin",
      1, "whisper-cli: 401 unauthorized, token " & secret)
    check secret notin msg
    check "***" in msg
    # the failure still says what failed and how
    check "voice engine whisper-cli failed (exit 1)" in msg
    check "unauthorized" in msg

  test "the raising path redacts too, whatever the engine said":
    let secret = "fake-api-key-4c8d02"
    let run: RunCommandFn =
      proc(argv: seq[string], stdin: string,
        env: StringTableRef): (int, string) {.closure.} =
        return (1, "tts-cli: unauthorized: " & secret & "\n")
    try:
      discard externalStt(run, "COHERE_API_KEY=" & secret & " tts-cli",
        "/tmp/a.wav")
      assert false, "must raise"
    except CatchableError as exc:
      check secret notin exc.msg
      check "***" in exc.msg
      check "tts-cli" in exc.msg

  test "an argument that is not a credential stays readable":
    # Over-redaction is its own bug: the model path in the stderr is the
    # whole reason the failure prints what the engine printed.
    let msg = engineFailure("MODEL=base.bin whisper-cli -m base.bin", 1,
      "whisper-cli: cannot open base.bin")
    check "cannot open base.bin" in msg
    check "***" notin msg

  test "a plain failure keeps its name, its exit code and its detail":
    let msg = engineFailure("whisper-cli -m model.bin", 1,
      "  whisper-cli: cannot open model.bin  \n")
    check msg ==
      "voice engine whisper-cli failed (exit 1): " &
      "whisper-cli: cannot open model.bin"

  test "a shouty engine is capped, like every other gateway line":
    # the redaction comes with `safe_exception`'s 500-character cap: a
    # terminal line is a log line, not a transcript of the engine
    let label = "voice engine whisper-cli failed (exit 1): "
    let msg = engineFailure("whisper-cli -m model.bin", 1, "x".repeat(900))
    check msg.len == label.len + 500
    check msg.endsWith("x")

# ── the recorder spool ────────────────────────────────────────────────

suite "phase 7d1 external mic":
  test "the recorder argv ends with the spool path, and the file is ours":
    var seenArgv: seq[string] = @[]
    let starter: MicStarter =
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        seenArgv = argv
        return MicProcess(
          alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard)
    let mic = externalMic(starter, "arecord -q -t raw", "/tmp/waku.s16")
    check seenArgv == @["arecord", "-q", "-t", "raw", "/tmp/waku.s16"]
    check mic.engine == "arecord"
    check mic.path == "/tmp/waku.s16"
    check micPending(mic) == 0

  test "pending counts samples, read takes exactly what it asks for":
    let path = spool()
    defer: removeFile(path)
    writeRaw(path, seq[int16](@[1000i16, 2000i16, 3000i16, 4000i16, 5000i16, 6000i16]))
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    check micPending(mic) == 6
    let first = micRead(mic, 4)
    check first.len == 4
    check first[0] == 1000.0f32 / 32768.0f32
    check first[3] == 4000.0f32 / 32768.0f32
    check micPending(mic) == 2
    let rest = micRead(mic, 2)
    check rest.len == 2
    check micPending(mic) == 0

  test "drain drops the backlog and says how much":
    let path = spool()
    defer: removeFile(path)
    writeRaw(path, seq[int16](@[1000i16, 2000i16, 3000i16]))
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    let dropped = micDrain(mic)
    check dropped == 3
    check micPending(mic) == 0
    check micDrain(mic) == 0
    # audio captured while Waku spoke is gone: the wake scanner cannot
    # hear its own tail
    appendRaw(path, seq[int16](@[9000i16]))
    check micPending(mic) == 1

  test "a read with nothing to read waits, then gives up by name":
    let path = spool()
    defer: removeFile(path)
    writeFile(path, "")
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    try:
      discard micRead(mic, 1600, timeoutMs = 40)
      assert false, "must raise"
    except CatchableError as exc:
      check "cat" in exc.msg
      check "1600" in exc.msg

  test "a dead recorder raises instead of waiting out the timeout":
    let path = spool()
    defer: removeFile(path)
    writeFile(path, "")
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = false,
          stop: proc() {.closure.} = discard), "arecord", path)
    try:
      discard micRead(mic, 1600, timeoutMs = 5000)
      assert false, "must raise"
    except CatchableError as exc:
      check "arecord" in exc.msg

  test "close stops the recorder once and refuses later reads":
    let path = spool()
    writeRaw(path, seq[int16](@[1000i16, 2000i16]))
    var stops = 0
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = inc stops), "cat", path)
    discard micRead(mic, 2)
    micClose(mic)
    micClose(mic)
    check stops == 1
    try:
      discard micRead(mic, 2, timeoutMs = 40)
      assert false, "must raise"
    except CatchableError as exc:
      check "cat" in exc.msg

  test "the spool is recycled once it outgrows its cap":
    let path = spool()
    defer: removeFile(path)
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    check not needsMicRecycle(mic, 1024)
    appendRaw(path, seq[int16](@[1000i16, 2000i16, 3000i16, 4000i16]))  # 8 bytes
    check needsMicRecycle(mic, 4)
    check not needsMicRecycle(mic, 8)
    discard micDrain(mic)
    # The cap is on the FILE, not the unread backlog (slice 9): draining
    # moves the read offset, it does not shrink the spool, so the
    # recycle is still due after a drain — the old pin said the opposite
    # and so certified the unbounded-growth bug.
    check needsMicRecycle(mic, 4)
    # It stops being due only when the file itself is small again (a
    # recycled recorder starts a fresh spool).
    writeFile(path, "ab")
    check not needsMicRecycle(mic, 4)

  test "a take is block-aligned: every pending sample, zero-padded":
    let path = spool()
    defer: removeFile(path)
    writeRaw(path, seq[int16](@[1000'i16, -1000'i16, 2000'i16]))  # 3 samples
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    let take = micReadAll(mic)
    check take.len == micBlock          # zero-padded to one 100ms block
    check take[0] == 1000.0f32 / 32768.0f32
    check take[2] == 2000.0f32 / 32768.0f32
    check take[3] == 0.0f32             # the padding
    check micPending(mic) == 0
    check micReadAll(mic).len == 0      # nothing left: no empty block

  test "a take in whole blocks reads exactly what the recorder wrote":
    let path = spool()
    defer: removeFile(path)
    var whole = newSeq[int16](micBlock * 2)
    for i in 0 ..< whole.len:
      whole[i] = int16(i mod 3000)
    writeRaw(path, whole)
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    let take = micReadAll(mic)
    check take.len == micBlock * 2
    check take[0] == 0.0f32
    check take[1] == 1.0f32 / 32768.0f32

  test "closing removes the spool, so the next take starts clean":
    let path = spool()
    writeRaw(path, seq[int16](@[1000'i16, 2000'i16]))
    check fileExists(path)
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    discard micRead(mic, 2)
    micClose(mic)
    check not fileExists(path)
    micClose(mic)   # idempotent: the second call must not raise

suite "slice 9 spool contract":
  test "splitCommand strips only the LEADING NAME=value run":
    # The documented form `HF_TOKEN=... whisper-cli` (slice 9): the
    # leading assignments are the child's env, not argv — left in argv
    # they became argv[0] and the program never ran. Assignment-looking
    # tokens AFTER the program are arguments and stay.
    check splitCommand("HF_TOKEN=fake A=1 whisper-cli -m MODEL=base.bin") ==
      @["whisper-cli", "-m", "MODEL=base.bin"]
    check splitCommand("whisper-cli FOO=bar --opt=x") ==
      @["whisper-cli", "FOO=bar", "--opt=x"]
    check splitCommand("A=1").len == 0
    check splitCommand("arecord -q") == @["arecord", "-q"]

  test "drain keeps pos on a sample boundary":
    # A recorder caught mid-sample leaves an odd tail byte; drain must
    # park pos BEFORE it, so the next sample pairs the orphan byte with
    # the byte that follows instead of reading every sample shifted.
    let path = spool()
    defer: removeFile(path)
    writeRaw(path, @[1000i16])
    writeFile(path, readFile(path) & "\xff")  # 1 sample + stray byte
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    check micDrain(mic) == 1
    check mic.pos == 2
    writeFile(path, readFile(path) & "\x00")  # completes sample 0x00FF
    check micPending(mic) == 1
    let got = micRead(mic, 1)
    check got.len == 1
    check got[0] == 255.0f32 / 32768.0f32

  test "close removes the spool even when stopping the recorder fails":
    let path = spool()
    writeFile(path, "abcd")
    var stops = 0
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} =
            inc stops
            raise newException(IOError, "recorder stuck")), "cat", path)
    var raised = false
    try:
      micClose(mic)
    except CatchableError:
      raised = true
    check not raised
    check stops == 1
    check not fileExists(path)
    micClose(mic)   # still idempotent after the failure
    check stops == 1

  test "a missing recorder binary is a nil starter result, not a raw OS error":
    check startRecorderLive(@["/no/such/waku-recorder-slice9"], nil).isNil

  test "the default spool is minted privately before the recorder starts":
    # Slice 9: the predictable waku-voice-<pid>.s16 in the shared temp
    # dir could be preplanted as a symlink for the recorder to follow.
    # The default spool must exist (exclusive, 0600) AT STARTER TIME,
    # under an unpredictable name.
    var seenPath = ""
    var existedAtStart = false
    var permsOk = false
    let starter: MicStarter =
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        seenPath = argv[^1]
        existedAtStart = fileExists(seenPath)
        when defined(posix):
          if existedAtStart:
            let perms = getFilePermissions(seenPath)
            permsOk = fpUserRead in perms and fpUserWrite in perms and
              fpGroupRead notin perms and fpOthersRead notin perms and
              fpGroupWrite notin perms and fpOthersWrite notin perms and
              fpUserExec notin perms
        return MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard)
    let mic = externalMic(starter, "arecord -q")
    defer: micClose(mic)
    check mic.path == seenPath
    check seenPath != getTempDir() / ("waku-voice-" &
      $getCurrentProcessId() & ".s16")
    check existedAtStart
    when defined(posix):
      check permsOk
    check not symlinkExists(seenPath)

  test "a nil mic answers every proc instead of crashing":
    let noMic: ExternalMic = nil
    micClose(noMic)
    check micPending(noMic) == 0
    check micDrain(noMic) == 0
    check not needsMicRecycle(noMic)
    check micReadAll(noMic).len == 0

  test "parseCommand lifts the leading run into the env, once per name":
    let parsed = splitCommandWithEnv("HF_TOKEN=fake A=1 A=2 whisper-cli -m M=1")
    check parsed.argv == @["whisper-cli", "-m", "M=1"]
    check parsed.env.len == 2
    check parsed.env["HF_TOKEN"] == "fake"
    check parsed.env["A"] == "2"
    check splitCommandWithEnv("say -v Daniel").env.len == 0

  test "the ears get stripped argv and the assignments as env":
    var seenArgv: seq[string] = @[]
    var seenEnv: StringTableRef = nil
    let run: RunCommandFn =
      proc(argv: seq[string], stdin: string,
          env: StringTableRef): (int, string) {.closure.} =
        seenArgv = argv
        seenEnv = env
        return (0, "heard")
    check externalStt(run, "HF_TOKEN=fake whisper-cli -m model.bin",
      "/tmp/a.wav") == "heard"
    check seenArgv == @["whisper-cli", "-m", "model.bin", "/tmp/a.wav"]
    check seenEnv["HF_TOKEN"] == "fake"
    check seenEnv.len == 1
    # A command that is ONLY assignments is an unwired engine.
    try:
      discard externalStt(run, "HF_TOKEN=fake", "/tmp/a.wav")
      assert false, "must raise"
    except CatchableError as exc:
      check "WAKU_STT_COMMAND" in exc.msg

  test "the mouth and the recorder get the same strip+apply":
    var ttsArgv: seq[string] = @[]
    var ttsEnv: StringTableRef = nil
    let run: RunCommandFn =
      proc(argv: seq[string], stdin: string,
          env: StringTableRef): (int, string) {.closure.} =
        ttsArgv = argv
        ttsEnv = env
        return (0, "")
    check externalTts(run, "ESPEAK_DATA=x say -v Daniel", "hi")
    check ttsArgv == @["say", "-v", "Daniel"]
    check ttsEnv["ESPEAK_DATA"] == "x"
    check not externalTts(run, "ESPEAK_DATA=x", "hi")
    var micArgv: seq[string] = @[]
    var micEnv: StringTableRef = nil
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        micArgv = argv
        micEnv = env
        return MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard),
      "RECORDER_FLAG=1 arecord -q", "/tmp/waku-slice9-mic.s16")
    check micArgv == @["arecord", "-q", "/tmp/waku-slice9-mic.s16"]
    check micEnv["RECORDER_FLAG"] == "1"
    check mic.engine == "arecord"

  test "redaction still covers a stripped assignment the engine echoes":
    let secret = "fake-token-9f3a71"
    let run: RunCommandFn =
      proc(argv: seq[string], stdin: string,
          env: StringTableRef): (int, string) {.closure.} =
        return (1, "whisper-cli: 401 token " & env["HF_TOKEN"])
    try:
      discard externalStt(run, "HF_TOKEN=" & secret & " whisper-cli",
        "/tmp/a.wav")
      assert false, "must raise"
    except CatchableError as exc:
      check secret notin exc.msg
      check "***" in exc.msg
      check "voice engine whisper-cli failed (exit 1)" in exc.msg

  test "a short spool read advances pos by samples read, not asked":
    # The readBuffer-count pin: the spool holds 3 samples but 4 were
    # asked for (a truncation between the pending check and the read
    # in `micRead`). Pos must land at EOF (6), not one block past it
    # (8) — the old discard-the-count code skipped future audio.
    let path = spool()
    defer: removeFile(path)
    writeRaw(path, @[1000i16, 2000i16, 3000i16])
    let mic = externalMic(
      proc(argv: seq[string], env: StringTableRef): MicProcess {.closure.} =
        MicProcess(alive: proc(): bool {.closure.} = true,
          stop: proc() {.closure.} = discard), "cat", path)
    let got = micReadOnce(mic, 4)
    check got.len == 3
    check got[2] == 3000.0f32 / 32768.0f32
    check mic.pos == 6
    # And a torn final byte stays unconsumed for the next read.
    writeFile(path, readFile(path) & "\x2a")
    let one = micReadOnce(mic, 1)
    check one.len == 0
    check mic.pos == 6

  test "a live engine child gets assignments + session vars, not secrets":
    let envBin = findExe("env")
    if envBin.len == 0:
      echo "SKIP: no `env` binary to report what a child was given"
      skip()
    else:
      let noSecret = "WAKU_SLICE9_PLANTED_SECRET"
      let saved = getEnv(noSecret)
      let wasSet = existsEnv(noSecret)
      putEnv(noSecret, "hunter2")
      defer:
        if wasSet: putEnv(noSecret, saved)
        else: delEnv(noSecret)
      let assignments = newStringTable()
      assignments["HF_TOKEN"] = "fake-live-token"
      let (code, output) = runCommandLive(@[envBin], "", assignments)
      check code == 0
      check "HF_TOKEN=fake-live-token" in output
      check "PATH=" in output
      check "WAKU_SLICE9_PLANTED_SECRET=hunter2" notin output

suite "recorder stderr drain (OCR followups T3)":
  proc writeScript(path, body: string) =
    writeFile(path, body)
    discard execCmdEx("chmod +x " & path)

  proc waitForFile(path: string, timeoutSec: float): bool =
    let deadline = epochTime() + timeoutSec
    while epochTime() < deadline:
      if fileExists(path):
        return true
      sleep(25)
    fileExists(path)

  test "a recorder flooding stderr keeps recording; stop needs no kill":
    # RED pre-fix: the recorder's stderr pipe was never drained, so the
    # flood blocked the writer at the OS pipe buffer — the marker and
    # spool bytes after the flood never landed, and stop only finished
    # via the SIGKILL grace. The pin polls ONLY the marker file (never
    # alive()/the mic), so a drain that waited for polling would fail:
    # the sink must be concurrent. argv: $1 marker, $2 spool (last).
    let tag = "waku-floodrec-" & $getCurrentProcessId()
    let script = getTempDir() / (tag & ".sh")
    let marker = getTempDir() / (tag & ".done")
    let spool = getTempDir() / (tag & ".s16")
    for p in [marker, spool]:
      if fileExists(p): removeFile(p)
    writeScript(script,
      "#!/bin/sh\n" &
      "head -c 262144 /dev/zero | tr '\\0' 'e' >&2\n" &
      "printf 'ABCD' >> \"$2\"\n" &
      "touch \"$1\"\n" &
      "exec sleep 30\n")
    let mic = startRecorderLive(@[script, marker, spool], nil)
    check not mic.isNil
    let flooded = waitForFile(marker, 5.0)
    let stopStart = epochTime()
    if not mic.isNil:
      mic.stop()
    let stopElapsed = epochTime() - stopStart
    check flooded
    check fileExists(spool) and readFile(spool) == "ABCD"
    check stopElapsed < 1.5
    for p in [script, marker, spool]:
      if fileExists(p): removeFile(p)

  test "a genuinely stuck recorder still stops bounded via the kill path":
    # Triangulation: draining must not soften slice 4's bounded reap —
    # a recorder ignoring SIGTERM is SIGKILLed after the grace and stop
    # still returns on its own instead of hanging the turn.
    let tag = "waku-stuckrec-" & $getCurrentProcessId()
    let script = getTempDir() / (tag & ".sh")
    let marker = getTempDir() / (tag & ".done")
    if fileExists(marker): removeFile(marker)
    writeScript(script,
      "#!/bin/sh\n" &
      "trap '' TERM\n" &
      "touch \"$1\"\n" &
      "while true; do sleep 2; done\n")
    let mic = startRecorderLive(@[script, marker], nil)
    check not mic.isNil
    check waitForFile(marker, 5.0)
    let stopStart = epochTime()
    if not mic.isNil:
      mic.stop()
    let stopElapsed = epochTime() - stopStart
    check stopElapsed >= 1.8
    check stopElapsed < 6.0
    for p in [script, marker]:
      if fileExists(p): removeFile(p)
