## AWRITES helper pins (OCR slice 3, T6): the one temp+0600+rename seam.
## Offline only: real files under a temp dir, no sockets.
##
## The failure case rides `atomicWriteFile`'s `beforeRename` hook (the
## injected failure point between write and rename): when it raises, the
## previous target must survive byte-identical and no temp may remain.

import std/algorithm
import std/os
import std/strutils
import std/sysrand
import std/unittest

import ../src/atomicwrite

proc freshDir(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc dirNames(dir: string): seq[string] =
  for kind, path in walkDir(dir):
    result.add(extractFilename(path))
  result.sort()

proc modeIsUserOnly(path: string): bool =
  when defined(posix):
    let perms = getFilePermissions(path)
    return fpUserRead in perms and fpUserWrite in perms and
      fpGroupRead notin perms and fpGroupWrite notin perms and
      fpOthersRead notin perms and fpOthersWrite notin perms and
      fpGroupExec notin perms and fpOthersExec notin perms
  else:
    true

suite "atomicWriteFile":
  test "writes the content with mode 0600 and leaves no temp behind":
    let dir = freshDir("waku-atomic-basic")
    let path = dir / "secret.json"
    atomicWriteFile(path, "{\"token\":\"x\"}\n")
    assert readFile(path) == "{\"token\":\"x\"}\n"
    assert modeIsUserOnly(path)
    assert dirNames(dir) == @["secret.json"]
    removeDir(dir)

  test "replaces a loose-mode target and tightens it to 0600":
    let dir = freshDir("waku-atomic-tighten")
    let path = dir / "old.json"
    writeFile(path, "old")
    when defined(posix):
      setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead,
        fpOthersRead})
    atomicWriteFile(path, "new")
    assert readFile(path) == "new"
    assert modeIsUserOnly(path)
    assert dirNames(dir) == @["old.json"]
    removeDir(dir)

  test "a failure before rename leaves the previous target byte-identical":
    let dir = freshDir("waku-atomic-fail")
    let path = dir / "keep.json"
    writeFile(path, "previous-good-bytes")
    var raised = false
    try:
      atomicWriteFile(path, "half-written-new", beforeRename =
        proc() =
          raise newException(IOError, "injected failure"))
    except IOError:
      raised = true
    assert raised
    assert readFile(path) == "previous-good-bytes"
    assert dirNames(dir) == @["keep.json"]
    removeDir(dir)

  test "a failure before rename on a new file leaves nothing behind":
    let dir = freshDir("waku-atomic-fail-new")
    let path = dir / "never.json"
    try:
      atomicWriteFile(path, "data", beforeRename =
        proc() =
          raise newException(IOError, "injected failure"))
      assert false, "must raise"
    except IOError:
      discard
    assert not fileExists(path)
    assert dirNames(dir).len == 0
    removeDir(dir)

  test "publishing over a symlink replaces the link, never its victim":
    when defined(posix):
      let dir = freshDir("waku-atomic-symlink")
      let victim = dir / "victim.txt"
      writeFile(victim, "victim-bytes")
      let path = dir / "link.json"
      createSymlink(victim, path)
      atomicWriteFile(path, "fresh")
      assert readFile(victim) == "victim-bytes"
      assert readFile(path) == "fresh"
      assert modeIsUserOnly(path)
      # the link itself was replaced by a regular file
      assert not symlinkExists(path)
      removeDir(dir)

suite "createPrivateTemp (the exclusive recording seam)":
  test "creates a fresh 0600 file at an unpredictable path, twice":
    let dir = freshDir("waku-atomic-privtemp")
    let a = createPrivateTemp(dir, "waku-rec-", ".wav", "RIFFdata")
    let b = createPrivateTemp(dir, "waku-rec-", ".wav", "RIFFmore")
    assert a != b
    assert a.startsWith(dir / "waku-rec-") and a.endsWith(".wav")
    assert readFile(a) == "RIFFdata"
    assert readFile(b) == "RIFFmore"
    assert modeIsUserOnly(a) and modeIsUserOnly(b)
    removeFile(a)
    removeFile(b)
    removeDir(dir)

  test "never follows a pre-planted symlink at a guessed path":
    # The old voice spool name was predictable (`waku-voice-stt-<pid>.wav`):
    # a planted symlink there received the recording. The exclusive seam
    # mints its own name with O_EXCL, so the planted link is never opened.
    when defined(posix):
      let dir = freshDir("waku-atomic-privlink")
      let victim = dir / "victim.wav"
      writeFile(victim, "victim-audio")
      createSymlink(victim, dir / "waku-rec-guess.wav")
      let made = createPrivateTemp(dir, "waku-rec-", ".wav", "new-audio")
      assert made != dir / "waku-rec-guess.wav"
      assert readFile(victim) == "victim-audio"
      assert readFile(made) == "new-audio"
      assert modeIsUserOnly(made)
      removeDir(dir)

suite "writeFileExclusive":
  test "creates once at the exact path; a second create refuses":
    when defined(posix):
      let dir = freshDir("waku-atomic-exclusive")
      let path = dir / "SKILL.md"
      assert writeFileExclusive(path, "first")
      assert not writeFileExclusive(path, "second")
      assert readFile(path) == "first"
      assert modeIsUserOnly(path)
      removeDir(dir)

  test "random bytes round-trip through the seam":
    let dir = freshDir("waku-atomic-random")
    let path = dir / "blob.bin"
    let data = $urandom(64)
    atomicWriteFile(path, data)
    assert readFile(path) == data
    removeDir(dir)
