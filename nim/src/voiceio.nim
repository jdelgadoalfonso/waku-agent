## The three engines the stdlib binary does not ship, phase 7d1.
##
## `voice.nim` (7c) pinned the voice gateway with the audio left out: a
## `nil` seam raises an honest error naming the engine it waits for. This
## module is what fills those seams in, and it fills them with EXTERNAL
## COMMANDS instead of libraries, because the three things Python gets
## from `pip install 'waku-agent[voice]'` cannot live in one stdlib
## binary: a 74MB faster-whisper model, an 82M-parameter neural voice
## (kokoro) and a sound device. Rule 3's answer to a dependency is an
## opt-in behind an extra; in a single binary the honest equivalent is an
## opt-in command line that the person chooses to set.
##
##   WAKU_MIC_COMMAND  a recorder writing RAW mono s16le at 16kHz to the
##                     file named by its LAST argument
##                       arecord -q -f S16_LE -r 16000 -c 1 -t raw
##                       sox -q -r 16000 -c 1 -t raw
##                       ffmpeg -loglevel quiet -f s16le -ar 16000 -ac 1
##                             -i - -f s16le -y
##   WAKU_STT_COMMAND  the ears: reads the 16kHz mono WAV named by its
##                     last argument, prints the transcript on stdout
##                       whisper-cli -m ~/models/ggml-base.bin -nt
##   WAKU_TTS_COMMAND  the mouth: reads the speakable text on stdin
##                       say -v Daniel
##
## A missing command is not a failure: `voiceMain` says which one is
## missing and exits. That is the same posture as 7c's `sttSeamMissing`,
## one level up — the seam exists, and it is honest about what has to be
## installed to fill it.
##
## Nothing here is clever about audio: the decode is `s16le → float32`
## and the writer is a 44-byte RIFF/WAVE header plus s16le samples, both
## pinned byte-for-byte against Python (`struct.unpack` and the `wave`
## module) in `test_voiceio.nim`. The interesting decision is the
## recorder's SPOOL FILE: the mic writes into a file and the port reads
## from it, instead of a pipe, because a pipe cannot be drained without
## blocking — and `drain()` after Waku speaks is what stops the wake
## scanner from transcribing Waku's own voice. A file's backlog is a file
## offset, so draining is exact (`micDrain` moves the offset to the end),
## which is the whole reason this is a file and not a pipe.

import std/atomics
import std/math
import std/os
import std/osproc
import std/posix
import std/strtabs
import std/strutils
import std/tables
import std/times

import ./atomicwrite
import ./gateway
import ./procrun

proc le16(value: int): string =
  ## One little-endian 16-bit field (a WAV chunk is a byte layout, not
  ## a computation, and the byte order has to be explicit at every byte).
  result = newString(2)
  result[0] = char(value and 0xFF)
  result[1] = char((value shr 8) and 0xFF)

proc le32(value: int): string =
  ## One little-endian 32-bit field.
  result = newString(4)
  for i in 0 .. 3:
    result[i] = char((value shr (i * 8)) and 0xFF)

const
  externalMicMissing* = "voice mic is not wired: WAKU_MIC_COMMAND is " &
    "unset. The stdlib binary has no sound device, so the ears of the " &
    "mic are an external recorder that writes raw s16le at 16kHz to " &
    "the file named by its last argument (arecord, sox or ffmpeg)"
  externalSttMissing* = "voice SttFn is not wired: WAKU_STT_COMMAND is " &
    "unset. The 74MB faster-whisper ears are an external engine that " &
    "reads the WAV named by its last argument and prints the transcript"
  externalTtsMissing* = "voice TtsFn is not wired: WAKU_TTS_COMMAND is " &
    "unset. The kokoro/say mouth is an external engine that reads the " &
    "text on stdin — without it your replies stay text on screen"
  spoolCapBytes* = 32 * 1024 * 1024
    ## A spool cap of ~17 minutes of audio (16kHz s16le is 32KB/s). The
    ## port recycles the recorder between takes once the file passes it,
    ## because an always-listening session would otherwise grow a
    ## gigabyte-sized file in the temp dir (often a tmpfs, i.e. RAM).
    ## Recycling never happens mid-phrase: that is the freeze Python's
    ## first version had, re-opening the device per phase.
  micReadPollMs* = 5
    ## How often a read waiting for the recorder checks the spool. Small
    ## enough to feel like audio, big enough not to spin a core.

# ── s16le samples ─────────────────────────────────────────────────────

proc decodePcm16*(raw: string, carry: var string): seq[float32] =
  ## Little-endian signed 16-bit samples as float32 in [-1, 1], exactly
  ## what Python's `struct.unpack('<h', …)` / 32768.0 gives. A recorder
  ## hands bytes, not samples, so a chunk boundary can land mid-sample:
  ## the odd byte is left in `carry` and prepended to the next chunk.
  ## `carry` holds at most one byte.
  result = @[]
  var joined = carry
  joined.add(raw)
  carry = ""
  let whole = joined.len div 2
  if whole == 0:
    if joined.len > 0:
      carry = joined
    return result
  if joined.len mod 2 != 0:
    carry = joined[whole * 2 .. ^1]
  for i in 0 ..< whole:
    let lo = byte(joined[i * 2])
    let hi = byte(joined[i * 2 + 1])
    let bits = (int16(hi) shl 8) or int16(lo)
    result.add(bits.float32 / 32768.0f32)

proc pcm16Bytes*(samples: openArray[float32]): string =
  ## The other direction: samples as little-endian s16le, clipped to
  ## [-1, 1] the way a sound card clips. The scale is ASYMMETRIC, as
  ## every s16 encoder is: a full negative is -32768 (which decodes back
  ## to exactly -1.0) while a full positive is 32767 (which has no
  ## 32768 to reach, so +1.0 reads back as 0.999969482421875). Rounding
  ## is half-away-from-zero, which differs from Python's `round` (half to
  ## even) by one LSB on an exact .5 — the port never encodes one, and
  ## the pins against Python's `wave` output are byte-exact.
  result = newString(samples.len * 2)
  for i, sample in samples:
    let v = sample.float64
    var scaled = if v < 0.0: round(v * 32768.0) else: round(v * 32767.0)
    if scaled > 32767.0: scaled = 32767.0
    elif scaled < -32768.0: scaled = -32768.0
    let u = cast[uint16](int16(scaled.int))
    result[i * 2] = char(u and 0xFF'u16)
    result[i * 2 + 1] = char((u shr 8) and 0xFF'u16)

# ── the WAV the ears read ─────────────────────────────────────────────

proc wavHeader*(dataLen, sampleRate: int, channels = 1,
    bits = 16): string =
  ## The 44-byte canonical RIFF/WAVE header (`wave` module layout:
  ## `RIFF`/`fmt `/`data`, PCM, little-endian), with sizes already
  ## resolved. Shared by `encodeWav` and pinned on its own, so a header
  ## change cannot hide behind the data.
  const byteRateMul = 2  # 16-bit samples: two bytes per sample per channel
  let byteRate = sampleRate * channels * byteRateMul
  let blockAlign = channels * (bits div 8)
  result = "RIFF" & le32(36 + dataLen) & "WAVE" &
    "fmt " & le32(16) & le16(1) & le16(channels) &
    le32(sampleRate) & le32(byteRate) & le16(blockAlign) & le16(bits) &
    "data" & le32(dataLen)

proc encodeWav*(samples: openArray[float32],
    sampleRate = 16000): string =
  ## A whole WAV file: header + s16le samples, byte-for-byte what
  ## Python's `wave` module writes for the same frames (pinned in
  ## `test_voiceio.nim`).
  let pcm = pcm16Bytes(samples)
  result = wavHeader(pcm.len, sampleRate) & pcm

# ── the command contract ──────────────────────────────────────────────

type
  RunCommandFn* = proc(argv: seq[string], stdin: string,
      env: StringTableRef): tuple[code: int, output: string] {.closure.}
    ## Run one external engine to completion: argv (leading `NAME=value`
    ## assignments already stripped — see `splitCommandWithEnv`), optional
    ## stdin, the assignments as the child's extra env, and
    ## `(exit code, stdout + stderr)`. The live implementation is
    ## `runCommandLive` (a real subprocess); tests script it and read
    ## the argv and env back.
  MicProcess* = ref object
    ## One running recorder. Two facts about it, no more: is it still
    ## alive, and stop it. The process itself stays private to the live
    ## adapter, because a spool file is the whole interface.
    alive*: proc(): bool {.closure.}
    stop*: proc() {.closure.}
  MicStarter* = proc(argv: seq[string],
      env: StringTableRef): MicProcess {.closure.}
    ## Start a recorder whose last argument is the spool path, with the
    ## command's leading assignments as its extra env. A starter that
    ## returns nil is an honest failure, not a silent mic.

proc assignmentName(word: string): string =
  ## The `NAME` of a `NAME=value` variable assignment, or `""` when the
  ## token is an ordinary argument. The name has to look like a
  ## variable (letters, digits and underscores, not starting with a
  ## digit), so `--model=a.bin` and `/models/base=1.bin` are arguments.
  let eq = word.find('=')
  if eq < 1:
    return ""
  let name = word[0 ..< eq]
  if not (name[0] in {'A'..'Z', 'a'..'z', '_'}):
    return ""
  for c in name:
    if not (c in {'A'..'Z', 'a'..'z', '0'..'9', '_'}):
      return ""
  name

proc splitCommandWithEnv*(raw: string): tuple[argv: seq[string],
    env: StringTableRef] =
  ## `WAKU_*_COMMAND` parsed ONCE (OCR slice 9): split on whitespace,
  ## blanks dropped (a quoted path with spaces is NOT supported — the
  ## spool path lives in the temp dir, and a quoting scheme would be a
  ## knob nobody sets right), then the LEADING run of `NAME=value`
  ## assignments is lifted out as the child's env.
  ##
  ## The boundary is the leading run, exactly like a shell: once the
  ## program token appears, `NAME=value`-shaped tokens are ordinary
  ## arguments (`whisper-cli MODEL=base.bin` keeps `MODEL=base.bin` in
  ## argv) and flags keep theirs (`--model=a.bin` was never an
  ## assignment — `assignmentName` rejects the leading `-`). A repeated
  ## leading name keeps its last value, one table entry, like a shell.
  ## Before slice 9 these tokens were harvested for redaction but left
  ## in argv, so `HF_TOKEN=... whisper-cli` exec'd a program literally
  ## named `HF_TOKEN=...` and failed.
  result.env = newStringTable()
  let words = raw.splitWhitespace()
  var i = 0
  while i < words.len:
    let name = assignmentName(words[i])
    if name.len == 0:
      break
    result.env[name] = words[i][name.len + 1 .. ^1]
    inc i
  if i < words.len:
    result.argv = words[i .. ^1]

proc splitCommand*(raw: string): seq[string] =
  ## The argv half of `splitCommandWithEnv`: whitespace-split with the leading
  ## `NAME=value` run stripped (slice 9), so every consumer that asks
  ## "is a command configured, and what is argv[0]?" sees the program,
  ## never an assignment.
  splitCommandWithEnv(raw).argv

proc commandEnv(command: string): Table[string, string] =
  ## The `NAME=value` assignments a command line carries, as the `env`
  ## table `safeException` redacts from. A credential can only reach an
  ## external engine INSIDE `WAKU_STT_COMMAND`/`WAKU_TTS_COMMAND` (rule 2:
  ## nothing here reads the process environment), the way a CLI takes
  ## one: `HF_TOKEN=… whisper-cli`. WHICH names are credentials stays
  ## `safeException`'s suffix policy (`_TOKEN`, `_API_KEY`, `_SECRET`,
  ## `_PASSWORD`, at least 4 chars) instead of a second policy here.
  result = initTable[string, string]()
  # Raw tokens, not `splitCommand`: redaction must still see the
  # leading assignments `splitCommandWithEnv` strips out of argv (slice 9),
  # and keeps harvesting assignment-shaped tokens anywhere, as before.
  for word in command.splitWhitespace():
    let name = assignmentName(word)
    if name.len > 0:
      result[name] = word[name.len + 1 .. ^1]

proc engineFailure*(command: string, code: int, output: string): string =
  ## The message a failed engine raises: the command, the exit code and
  ## whatever the engine printed, so the terminal says why without the
  ## person re-running it by hand first. Composed through `safeException`
  ## like every other gateway path, so a credential the engine echoed is
  ## redacted — an engine that quotes its argv back on stderr would
  ## otherwise write a live token into a terminal log and a crash report.
  ## Two divergences from the wording this had before, both forced by the
  ## redaction: the engine named is the first token that is not a
  ## `NAME=value` assignment (a variable is not a program, and the
  ## assignment IS the secret), and the detail is capped at 500
  ## characters with an empty one reading `"no details"`, both exactly
  ## like every other gateway failure line.
  var head = ""
  for word in splitCommand(command):
    if assignmentName(word).len == 0:
      head = word
      break
  if head.len == 0:
    head = "the engine"
  let label = "voice engine " & head & " failed (exit " & $code & ")"
  safeException(label, if output.len > 0: output.strip() else: "",
    commandEnv(command))

proc externalStt*(run: RunCommandFn, command: string, wavPath: string): string =
  ## `Ears.transcribe` over the external engine: the WAV path is the
  ## LAST argument and the transcript comes back on stdout, stripped
  ## (Python's `Ears` joins stripped segments and strips the result, so a
  ## caller can treat what it gets as ready). An unset command raises
  ## naming the variable to set.
  let parsed = splitCommandWithEnv(command)
  if parsed.argv.len == 0:
    raise newException(CatchableError, externalSttMissing)
  let (code, output) = run(parsed.argv & @[wavPath], "", parsed.env)
  if code != 0:
    raise newException(CatchableError, engineFailure(command, code, output))
  return output.strip()

proc externalTts*(run: RunCommandFn, command: string, text: string): bool =
  ## `Mouth.speak` over the external engine: the speakable text goes on
  ## stdin (an argv would need quoting, and a reply can contain
  ## anything). `true` when the engine exited 0. An unset command
  ## returns `false` — a missing mouth is not a failure, it is the
  ## `(no TTS engine on this platform — …)` branch in plain text, and
  ## `voiceMain` says so once at startup.
  let parsed = splitCommandWithEnv(command)
  if parsed.argv.len == 0:
    return false
  let (code, _) = run(parsed.argv, text, parsed.env)
  return code == 0

# ── the recorder spool ────────────────────────────────────────────────

type
  ExternalMic* = ref object
    ## The ONE persistent mic (Python's `sd.InputStream`, opened once for
    ## the whole session and never re-opened — re-opening the device per
    ## phase is how the first version froze). Here it is a spool file
    ## plus the recorder writing into it: `pos` is this port's read
    ## offset, so `micDrain` is exact instead of best-effort, and the
    ## file is what makes "is the device still alive" answerable without
    ## a device.
    path*: string
    pos*: int
    engine*: string
    process*: MicProcess
    closed*: bool

proc externalMic*(starter: MicStarter, command: string,
    pathTo = ""): ExternalMic =
  ## Bind the spool and start the recorder with the path as its last
  ## argument. `path` defaults to a PRIVATE temp file (slice 9): minted
  ## through the atomicwrite seam — unpredictable name, `O_EXCL`,
  ## mode 0600 — before the recorder starts, so the old predictable
  ## `waku-voice-<pid>.s16` in the shared temp dir can no longer be
  ## preplanted as a symlink for the recorder to follow (ffmpeg `-y`
  ## happily truncates through one). An explicit `pathTo` stays the
  ## caller's own file and its own responsibility (tests drive those);
  ## production always takes the default. A blank command, a nil
  ## starter or a starter that declines raises naming
  ## `WAKU_MIC_COMMAND` — the honest answer instead of a silent mic —
  ## and a minted spool is removed again on any start failure.
  let parsed = splitCommandWithEnv(command)
  if parsed.argv.len == 0 or starter.isNil:
    raise newException(CatchableError, externalMicMissing)
  var path = pathTo
  var minted = false
  if path.len == 0:
    try:
      path = createPrivateTemp(getTempDir(), "waku-voice-", ".s16", "")
      minted = true
    except CatchableError:
      raise newException(CatchableError, externalMicMissing)
  var handle: MicProcess
  try:
    handle = starter(parsed.argv & @[path], parsed.env)
  except CatchableError:
    if minted:
      discard tryRemoveFile(path)
    raise
  if handle.isNil:
    if minted:
      discard tryRemoveFile(path)
    raise newException(CatchableError, externalMicMissing)
  ExternalMic(path: path, pos: 0, engine: parsed.argv[0], process: handle,
    closed: false)

proc micPending*(m: ExternalMic): int =
  ## `isNil` is not paranoia: a caller that could not open a recorder
  ## holds nil, and every mic proc below has to answer for it instead of
  ## taking the whole session down.
  ## Samples the recorder has written and this port has not read — the
  ## spool's answer to `stream.read_available`. Zero once the take is
  ## consumed; a missing file reads as zero (the recorder never wrote).
  if m.isNil or not fileExists(m.path):
    return 0  # the recorder has not written its first byte yet
  let size = getFileSize(m.path)
  if size < m.pos:
    return 0
  (size - m.pos) div 2

proc spoolSize(m: ExternalMic): int =
  ## The recorder's file size right now, zero when it is not there yet.
  if fileExists(m.path): getFileSize(m.path) else: 0

proc micDrain*(m: ExternalMic): int =
  ## Throw the backlog away, exactly like `drain()` after Waku speaks:
  ## the offset jumps to the end of the file, so the wake scanner cannot
  ## transcribe the tail of Waku's own voice. Returns how many samples
  ## were dropped (zero is a valid answer). One size snapshot decides
  ## both numbers, and `pos` lands on a SAMPLE boundary (slice 9): the
  ## recorder may be mid-sample when drained, and parking on the odd
  ## byte would byte-shift every sample that follows.
  if m.isNil:
    return 0
  let size = spoolSize(m)
  let pending = if size > m.pos: (size - m.pos) div 2 else: 0
  m.pos = size - (size mod 2)
  pending

proc needsMicRecycle*(m: ExternalMic, cap = spoolCapBytes): bool =
  ## Whether the spool FILE has outgrown its cap (`spoolCapBytes`). The
  ## caller recycles BETWEEN takes, never mid-phrase. Slice 9: the cap
  ## is on the file size, not the unread backlog — in steady operation
  ## the caller reads (or drains) constantly, so backlog stayed near
  ## zero forever while the spool grew ~32KB/s unbounded on a tmpfs.
  if m.isNil:
    return false
  spoolSize(m) > cap

proc micReadOnce*(m: ExternalMic, frameCount: int): seq[float32]
  ## Forward declaration: `micRead` waits, then delegates the read.

proc micRead*(m: ExternalMic, frameCount: int, timeoutMs = 1000): seq[float32] =
  ## One block of `frameCount` samples, the `stream.read(block)` every
  ## voice state machine is built on. It WAITS for the recorder: audio
  ## arrives in real time, and a read that returned early would hand the
  ## command machines silence. Two honest failures: the recorder is gone
  ## (it exits, or its device is unplugged) or nothing arrived within
  ## `timeoutMs` (a muted or missing input). Both name the engine and
  ## the sample count, because "voice died" with no numbers is a
  ## miserable thing to debug at 1am.
  if m.isNil:
    raise newException(CatchableError, externalMicMissing)
  if m.closed:
    raise newException(CatchableError,
      "voice mic is closed: " & m.engine)
  var waited = 0
  while micPending(m) < frameCount:
    if not m.process.isNil and not m.process.alive():
      raise newException(CatchableError,
        "voice recorder " & m.engine & " stopped; no audio for " &
        $frameCount & " samples")
    if waited >= timeoutMs:
      raise newException(CatchableError,
        "voice recorder " & m.engine & " produced no audio for " &
        $frameCount & " samples in " & $timeoutMs & "ms")
    sleep(micReadPollMs)
    waited += micReadPollMs
  result = micReadOnce(m, frameCount)

proc micReadOnce*(m: ExternalMic, frameCount: int): seq[float32] =
  ## One immediate spool read of up to `frameCount` samples — the read
  ## half of `micRead` without the wait, exported so the short-read
  ## contract is pinnable (slice 9). The byte count `readBuffer`
  ## actually returns is honoured: `pos` advances only by whole samples
  ## actually read, never by the requested length. The old code
  ## discarded the count and jumped `pos` past a short read, decoding
  ## the zero-filled tail as silence and desyncing every later sample;
  ## a torn final byte is left unconsumed so the next read pairs it.
  ## One open per read: the recorder holds its own handle on the far
  ## end of the spool, and at a 10Hz read rate the open is noise next
  ## to the model call that follows it. A nil or closed mic is the
  ## same honest error `micRead` raises.
  if m.isNil:
    raise newException(CatchableError, externalMicMissing)
  if m.closed:
    raise newException(CatchableError,
      "voice mic is closed: " & m.engine)
  if frameCount <= 0:
    return @[]
  var raw = newString(frameCount * 2)
  let f = open(m.path, fmRead)
  try:
    f.setFilePos(m.pos)
    let n = f.readBuffer(addr raw[0], raw.len)
    let usable = n - (n mod 2)
    if usable < raw.len:
      raw.setLen(usable)
    m.pos += usable
  finally:
    f.close()
  var carry = ""
  result = decodePcm16(raw, carry)

proc micReadAll*(m: ExternalMic, chunk = 1600): seq[float32] =
  ## Everything the recorder has captured, read in whole `block`-sample
  ## reads. The LAST read is zero-padded when the spool ends mid-block,
  ## because a take that is not block-aligned is a take whose last
  ## millisecond is a partial sample every audio tool has to special-case.
  ## Nothing pending means no block at all (an empty read is silence, and
  ## silence that never happened is not a take).
  result = @[]
  if m.isNil:
    return result
  while micPending(m) > 0:
    let want = min(chunk, micPending(m))
    let got = micRead(m, want, timeoutMs = 0)
    if got.len < chunk:
      var padded = newSeq[float32](chunk)
      for i in 0 ..< got.len:
        padded[i] = got[i]
      result.add(padded)
    else:
      result.add(got)

proc micClose*(m: ExternalMic) =
  ## Stop the recorder, once, and remove its spool. Idempotent, because
  ## the wake loop and the command's own cleanup both call it and
  ## Python's `with sd.InputStream(...)` closed the stream in a `finally`
  ## too. Removing the file is what keeps the next take (push-to-talk
  ## reuses this process's path) from inheriting the last one's bytes; on
  ## POSIX the recorder's own handle stays valid until it exits, so the
  ## unlink cannot truncate audio it is still writing.
  if m.isNil or m.closed:
    return
  m.closed = true
  # Cleanup-first (slice 9): a stop that raises must not skip the spool
  # removal — and `closed` is already latched, so a retry would never
  # come. The stop failure is swallowed AFTER both attempts: micClose
  # runs from `finally` blocks where raising would mask the real error
  # and orphan the recording (private audio) in the temp dir.
  try:
    if not m.process.isNil and m.process.stop != nil:
      m.process.stop()
  except CatchableError:
    discard
  try:
    removeFile(m.path)
  except CatchableError:
    discard

# ── the live adapters ─────────────────────────────────────────────────

const voiceEnvAllowList = [
    "PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "LANGUAGE",
    "TERM", "TMPDIR", "TEMP", "TMP", "TZ", "DISPLAY", "WAYLAND_DISPLAY",
    "DBUS_SESSION_BUS_ADDRESS", "PULSE_SERVER", "PIPEWIRE_REMOTE",
    "CUDA_VISIBLE_DEVICES", "HF_HOME", "HF_HUB_CACHE", "PYTHONPATH",
    "LD_LIBRARY_PATH"]
  ## The session vars a local engine/recorder legitimately needs from
  ## the parent (slice 9): the executable search path, home/caches,
  ## locale, the audio/display session. Prefixes `LC_*` and `XDG_*` ride
  ## along too. Everything else — every token, key and credential the
  ## assistant happens to hold — stays in the parent; an engine that
  ## needs a specific var gets it the documented way, as a leading
  ## `NAME=value` assignment on its command line.

proc voiceChildEnv(overrides: StringTableRef): StringTableRef =
  ## The env a live engine/recorder actually spawns with: the
  ## allowlisted session vars, with the command's own assignments
  ## applied exactly once on top (table semantics). Passing `env` at
  ## all is what stops the old full-inheritance default in startProcess.
  result = newStringTable()
  for key, value in envPairs():
    if key in voiceEnvAllowList or key.startsWith("LC_") or
        key.startsWith("XDG_"):
      result[key] = value
  if not overrides.isNil:
    for key, value in overrides:
      result[key] = value

const runCommandTimeoutMs* = 120_000
  ## One engine run is bounded at two minutes. The old live adapter
  ## waited forever: a stuck or chatty engine (stdin written first,
  ## then stdout read to EOF, then stderr) could hang the turn —
  ## or deadlock it, once the engine filled a pipe nobody drained.

proc runCommandLive*(argv: seq[string], stdin: string,
    env: StringTableRef): tuple[code: int, output: string] =
  ## Run one engine and wait: stdout and stderr stay on SEPARATE pipes.
  ## Success answers stdout only, so an engine's own chatter on stderr
  ## (whisper-cli's `read_audio_data: …` lines, progress, warnings)
  ## never lands inside a transcription; failure answers stdout plus
  ## stderr, because an engine's error is usually on stderr and a
  ## person needs it. Stdin is the text the mouth speaks. The child
  ## spawns with `voiceChildEnv` (allowlist + the command's leading
  ## assignments), never the full parent environment. Mechanics
  ## (concurrent drain, cap, deadline, bounded reap) live in
  ## `procrun`; a timeout now answers code 124 with what was captured
  ## instead of hanging.
  if argv.len == 0:
    return (code: 127, output: "no command")
  let res = runProc(argv, stdinText = stdin, env = voiceChildEnv(env),
    timeoutMs = runCommandTimeoutMs)
  if res.code == 0:
    return (code: 0, output: res.stdout)
  if res.stdout.len > 0 and res.stderr.len > 0:
    return (code: res.code, output: res.stdout & "\n" & res.stderr)
  (code: res.code, output: res.stdout & res.stderr)

type RecorderDrain = ref object
  ## The recorder child's two pipe read-ends plus the flag its drain
  ## thread polls. The thread owns the reads; the main thread only
  ## ever stores the flag (atomically) and joins the thread in stop,
  ## before the Process is closed — so the thread can never read a
  ## closed, possibly reused fd.
  errFd: cint
  outFd: cint
  stopFlag: Atomic[int32]

proc recorderDrainLoop(state: RecorderDrain) {.gcsafe.} =
  ## Drain the recorder's stderr and stdout pipes to nowhere,
  ## concurrently with the recording (OCR followups T3). Nothing is
  ## retained — the sink is bounded by construction — because
  ## nothing ever read these pipes: the spool file is the recorder's
  ## whole output contract, and a recorder that fills the ~64 KiB
  ## pipe buffer on stderr chatter otherwise blocks mid-recording
  ## (its spool writes stall with it) until stop's kill path. The
  ## procrun sessions cannot drive this shape: they export no
  ## pump-once step, and `sessionWait` SIGKILLs at its deadline —
  ## right for run-to-completion children, wrong for a long-lived
  ## recorder nobody polls while the agent thinks or speaks. So the
  ## drain sits on the osproc handles this adapter already owns,
  ## one select round per fd, 20 ms flag poll when quiet.
  var buf: array[8192, char]
  var errEof = state.errFd < 0
  var outEof = state.outFd < 0
  while state.stopFlag.load() == 0:
    if errEof and outEof:
      break
    var readSet: TFdSet
    FD_ZERO(readSet)
    var maxFd = 0.cint
    if not errEof:
      FD_SET(state.errFd, readSet)
      maxFd = max(maxFd, state.errFd)
    if not outEof:
      FD_SET(state.outFd, readSet)
      maxFd = max(maxFd, state.outFd)
    var timeout = Timeval(tv_sec: posix.Time(0),
                          tv_usec: Suseconds(20_000))
    if select(maxFd + 1, addr readSet, nil, nil, addr timeout) <= 0:
      continue
    # A readable pipe read returns what is there (never waits to
    # fill): discarding it is the whole job. 0 is EOF — the child
    # and every inheritor of its write end are gone.
    if not errEof and FD_ISSET(state.errFd, readSet) != 0:
      if posix.read(state.errFd, addr buf[0], buf.len) <= 0:
        errEof = true
    if not outEof and FD_ISSET(state.outFd, readSet) != 0:
      if posix.read(state.outFd, addr buf[0], buf.len) <= 0:
        outEof = true

proc startRecorderLive*(argv: seq[string],
    env: StringTableRef): MicProcess =
  ## Start a long-running recorder: `argv[0]` is the command, the rest is
  ## its arguments (the spool path is already the last one). Its
  ## stdout and stderr pipes are drained-and-discarded by a
  ## concurrent thread (see `recorderDrainLoop`): the old shape left
  ## stderr undrained, so >64 KiB of chatter stalled the recording
  ## itself. The child spawns with `voiceChildEnv` like the engines,
  ## and a start failure (the binary is not there) answers nil — the
  ## `MicStarter` contract maps nil to the honest
  ## `externalMicMissing` line naming `WAKU_MIC_COMMAND`, instead of
  ## leaking a raw OS error (slice 9).
  var child: Process
  try:
    child = startProcess(argv[0], args = argv[1 .. ^1],
      env = voiceChildEnv(env), options = {poUsePath})
  except OSError:
    return nil
  let drain = RecorderDrain(
    errFd: cint(child.errorHandle()), outFd: cint(child.outputHandle()))
  var drainThread: Thread[RecorderDrain]
  var drainStarted = false
  try:
    createThread(drainThread, recorderDrainLoop, drain)
    drainStarted = true
  except CatchableError:
    discard  # no thread, no drain: the pre-T3 shape, still bounded on stop
  var drainJoined = false
  result = MicProcess(
    alive: proc(): bool {.closure.} = running(child),
    stop: proc() {.closure.} =
      try:
        if running(child):
          terminate(child)
      except OSError:
        discard
      # Bounded reap (the procrun rule): a recorder that shrugs off
      # SIGTERM gets SIGKILL after a grace, and stop still returns
      # instead of hanging the turn on waitForExit forever.
      proc exited(p: Process): bool =
        try:
          result = p.peekExitCode() != -1
        except OSError:
          result = true
      let graceEnd = epochTime() + 2.0
      while not exited(child) and epochTime() < graceEnd:
        sleep(20)
      if not exited(child):
        try:
          child.kill()
        except OSError:
          discard
        let killEnd = epochTime() + 1.0
        while not exited(child) and epochTime() < killEnd:
          sleep(20)
      # End the drain before closing the Process, so its thread can
      # never read a handle close() has freed (and the OS may have
      # reused). The thread polls the flag every select round, so
      # the join is bounded even if a grandchild of the recorder
      # still holds the pipes open after the kill.
      drain.stopFlag.store(1'i32)
      if drainStarted and not drainJoined:
        drainJoined = true
        joinThread(drainThread)
      try:
        child.close()
      except OSError, IOError:
        discard)
