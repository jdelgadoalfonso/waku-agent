## One atomic-write seam for every file Waku rewrites in place (OCR
## slice 3, AWRITES cluster).
##
## The pattern, everywhere it is used: create a uniquely-named temp file
## in the SAME directory with mode 0600 (`O_CREAT|O_EXCL`, so a planted
## symlink or a racing writer can never be followed or shared), write
## the whole content, fsync, close, then rename over the target. A
## reader sees the old file or the whole new one — never a torn write —
## and the replacement is user-only from its first byte, never briefly
## world-readable under the umask. The rename also replaces a symlink
## at the target instead of writing through it.
##
## Two shapes share the one exclusive-create core:
##
##   * `atomicWriteFile` — stage + rename in one call, for rewrites
##     (`SOUL.md`, token files, `mcp.json`, the dotenv, session files).
##     Its `beforeRename` hook is the injectable failure point the
##     tests use: raise there and the previous target survives
##     byte-identical with no temp left behind.
##   * `createPrivateTemp` — the exclusive file itself, for bytes that
##     are handed to an external process by path (the voice STT spool):
##     unpredictable name, `O_EXCL`, 0600, removed by the caller.
##
## Failures raise `IOError` (normalized from the `OSError` the rename
## can raise), after the staged temp is removed. Stdlib only.

import std/os
import std/strutils
import std/sysrand

when defined(posix):
  import std/posix

proc randomHex(byteCount: int): string =
  ## Unpredictable temp-name material from the OS CSPRNG.
  result = newStringOfCap(byteCount * 2)
  for b in urandom(byteCount):
    result.add(int(b).toHex(2).toLowerAscii())

when defined(posix):
  proc writeAll(fd: cint, data: string) =
    ## Every byte, or an `IOError`: `write` may return short counts.
    var offset = 0
    while offset < data.len:
      let n = posix.write(fd, cast[pointer](unsafeAddr data[offset]),
        data.len - offset)
      if n < 0 and osLastError() == OSErrorCode(EINTR):
        continue
      if n <= 0:
        raise newException(IOError,
          "atomic write: write failed (" & osErrorMsg(osLastError()) & ")")
      offset += n

  proc createExclusiveAt(path, data: string): bool =
    ## Create `path` `O_CREAT|O_EXCL` with mode 0600 and write `data`.
    ## False only when the name was already taken; any other failure
    ## raises `IOError` and removes the partial file.
    let fd = posix.open(path.cstring, O_CREAT or O_EXCL or O_WRONLY, 0o600)
    if fd < 0:
      if osLastError() == OSErrorCode(EEXIST):
        return false
      raise newException(IOError,
        "atomic write: cannot create " & path & " (" &
        osErrorMsg(osLastError()) & ")")
    try:
      writeAll(fd, data)
      if posix.fsync(fd) != 0:
        raise newException(IOError,
          "atomic write: fsync failed (" & osErrorMsg(osLastError()) & ")")
    except CatchableError:
      discard posix.close(fd)
      try:
        removeFile(path)
      except CatchableError:
        discard
      raise
    discard posix.close(fd)
    return true
else:
  proc createExclusiveAt(path, data: string): bool =
    ## Best-effort non-posix twin: a fresh unpredictable name checked,
    ## then plain write + chmod before the caller renames or uses it.
    ## (Waku's supported platforms are posix; this keeps the API whole.)
    if fileExists(path) or symlinkExists(path):
      return false
    writeFile(path, data)
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    true

proc createPrivateTemp*(dir, prefix, suffix, data: string): string =
  ## A new private file in `dir`: unpredictable name (`prefix` +
  ## CSPRNG hex + `suffix`), created `O_EXCL` with mode 0600, holding
  ## exactly `data`, already closed. The caller owns the path and
  ## removes it (the voice spool does, in a `finally`).
  ## Raises `IOError` when no fresh name could be created.
  let base = if dir.len > 0: dir else: "."
  for _ in 0 ..< 100:
    let path = base / (prefix & randomHex(12) & suffix)
    if createExclusiveAt(path, data):
      return path
  raise newException(IOError,
    "atomic write: cannot create a private temp file in " & base)

proc writeFileExclusive*(path, data: string): bool =
  ## Write `data` to `path` only if `path` does not exist yet — one
  ## `O_EXCL` create at mode 0600, no check-then-write race. False
  ## when the file was already there; `IOError` on any other failure,
  ## with no partial file left behind.
  let parent = parentDir(path)
  if parent.len > 0:
    createDir(parent)
  createExclusiveAt(path, data)

proc stageAtomicWrite*(path, data: string): string =
  ## Phase one of a rewrite: the new content, complete and fsynced, in
  ## a private temp beside `path`. Publish with `publishAtomicWrite`
  ## (or abandon with `discardStage`). Splitting the phases is what
  ## lets a caller prepare two replacements before either lands.
  let parent = parentDir(path)
  if parent.len > 0:
    createDir(parent)
  createPrivateTemp(if parent.len > 0: parent else: ".", ".waku-tmp-",
    ".tmp", data)

when defined(posix):
  proc fsyncParentDir(path: string) =
    ## Best-effort durability for the rename itself. Some filesystems
    ## refuse fsync on a directory; the file's own fsync already ran,
    ## so a refusal here is not a failed write.
    let parent = parentDir(path)
    if parent.len == 0:
      return
    let fd = posix.open(parent.cstring, O_RDONLY)
    if fd >= 0:
      discard posix.fsync(fd)
      discard posix.close(fd)

proc publishAtomicWrite*(tmp, path: string) =
  ## Phase two: rename the staged temp over `path` (same directory, so
  ## this is a rename, never a copy). On failure the temp is removed
  ## and the error surfaces as `IOError`; `path` keeps its old bytes.
  try:
    moveFile(tmp, path)
  except OSError, IOError:
    let detail = getCurrentExceptionMsg()
    try:
      removeFile(tmp)
    except CatchableError:
      discard
    raise newException(IOError, detail)
  when defined(posix):
    fsyncParentDir(path)

proc discardStage*(tmp: string) =
  ## Abandon a staged temp: remove it, never raise.
  try:
    removeFile(tmp)
  except CatchableError:
    discard

proc atomicWriteFile*(path, data: string,
    beforeRename: proc() {.closure.} = nil) =
  ## Rewrite `path` with `data` atomically: private temp in the same
  ## directory (0600, fsynced), then rename over the target.
  ## `beforeRename` runs between the two phases — the seam's injectable
  ## failure point for tests; production passes nil. Any failure
  ## raises `IOError`, leaves the previous target byte-identical, and
  ## leaves no temp behind.
  let tmp = stageAtomicWrite(path, data)
  try:
    if not beforeRename.isNil:
      beforeRename()
  except CatchableError:
    discardStage(tmp)
    raise
  publishAtomicWrite(tmp, path)
