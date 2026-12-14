## Skill install (T5): a compiled skill joins the worker plugin channel.
##
## Installing copies the cached .so into `<home>/plugins/<manifest name>.so`
## — the one directory `pluginRunHeadless` and the worker resolver read —
## so a compiled skill runs headless with the same code path a hand-written
## plugin worker uses. The path stem MUST equal the manifest name: the
## worker route resolves `<home>/plugins/<name>.so` from the manifest name.
##
## Concurrency (S12): two turns installing the same skill would otherwise
## copy onto one target at once, and a reader could load half a library.
## The write is therefore guarded by a lock file beside the target, and the
## copy itself goes through a sibling temporary that is renamed into place
## — so even a reader that takes no lock sees a whole file. The lock is a
## lock FILE, not an in-process mutex: two turns can be two processes.
## The lock carries a per-acquire owner token (OCR INST): a stale
## takeover re-verifies the token it judged stale immediately before
## unlinking, and release removes the file only on a token match, so
## a taken-over holder can never delete its successor's live lock.

import std/json
import std/os
import std/strutils
import std/sysrand
import std/times

when defined(posix):
  import std/posix

import ./skillcache
import ./skillgraph

const
  installLockWaitMs* = 2_000
    ## How long an install waits for another process's lock. The lock
    ## covers one file copy, measured in milliseconds, so waiting longer
    ## would only delay a turn that can fall back to text mode.
  installLockStaleMs* = 300_000
    ## A lock older than this is presumed abandoned (a process killed
    ## mid-copy) and is taken over. Minutes-old means nobody is coming
    ## back; the bound is far above the copy it guards.
  installLockPollMs = 25
    ## Poll interval while another process holds the lock.

type
  SkillInstallResult* = object
    ok*: bool
    soPath*: string
    recentlyCompiled*: bool
      ## This call compiled the skill (false on a cache hit).
    replaced*: bool
      ## A different library already sat at the install path, so a running
      ## process keeps serving the old one until restart (plugin contract).
    error*: string

proc installLockPath(pluginsDir, name: string): string =
  ## `<plugins>/<name>.lock`, beside the target it guards.
  pluginsDir / (name & ".lock")

proc newLockToken(): string =
  ## One acquire's owner token: OS-random hex, written into the lock
  ## file by its creator and checked on every delete after that.
  for b in urandom(16):
    result.add(toHex(int(b), 2).toLowerAscii())

proc createLockFile(path, token: string): bool =
  ## Exclusively create the lock carrying `token`: true only for the
  ## creator, so two installers can never both believe they own it.
  ## `open` with O_CREAT|O_EXCL is the atomic primitive; mkdir is its
  ## portable twin.
  when defined(posix):
    while true:
      let fd = posix.open(path.cstring, O_CREAT or O_EXCL or O_WRONLY, 0o644)
      if fd >= 0:
        if token.len > 0:
          discard posix.write(fd, cast[pointer](token.cstring), token.len)
        discard posix.close(fd)
        return true
      if osLastError() == OSErrorCode(EINTR):
        continue
      return false
  else:
    result = createDir(path)
    if result:
      try:
        writeFile(path / "owner", token)
      except IOError, OSError:
        discard

proc readLockToken(path: string): string =
  ## The token currently recorded in the lock, "" when unreadable. A
  ## lock in its create-to-write window reads "", which can never be
  ## stale (age ~0) and matches no releaser's token.
  try:
    when defined(posix):
      result = readFile(path).strip()
    else:
      result = readFile(path / "owner").strip()
  except IOError, OSError:
    result = ""

proc dropLockFile*(path, token: string) =
  ## Release the lock ONLY when it still carries `token`: a holder
  ## whose lock was stale-taken-over must not delete its successor's.
  ## A missing lock is not an error.
  if token.len == 0 or readLockToken(path) != token:
    return
  try:
    when defined(posix):
      removeFile(path)
    else:
      removeDir(path)
  except OSError:
    discard

proc lockAgeMs(path: string): int64 =
  ## How long ago the lock was created, in milliseconds.
  (getTime() - getLastModificationTime(path)).inMilliseconds

proc takeStaleLock(path: string, staleMs: int): bool =
  ## Remove a lock older than the bound — but only the exact lock
  ## judged stale: the token is read, the age checked, and the token
  ## re-read immediately before the unlink, so a successor created
  ## in between (different token) is never deleted by mistake. A
  ## lock that disappears mid-check is simply gone for the next try.
  if not (fileExists(path) or dirExists(path)):
    return false
  let seen = readLockToken(path)
  try:
    if lockAgeMs(path) <= staleMs:
      return false
  except OSError:
    return false
  if readLockToken(path) != seen:
    return false
  try:
    when defined(posix):
      removeFile(path)
    else:
      removeDir(path)
  except OSError:
    return false
  result = not (fileExists(path) or dirExists(path))

proc acquireInstallLock*(pluginsDir, name: string,
                         lockWaitMs, lockStaleMs: int):
    tuple[ok: bool, path: string, token: string, error: string] =
  ## Poll for the lock until `lockWaitMs` runs out. A lock older than
  ## `lockStaleMs` is abandoned, so it is taken over (token-verified)
  ## and the wait continues instead of deadlocking every later
  ## install behind a crashed process. The wait is counted in polls,
  ## not wall-clock deadlines, so a clock jump cannot expire it.
  result = (ok: false, path: installLockPath(pluginsDir, name),
    token: newLockToken(), error: "")
  var waitsLeft = max(0, lockWaitMs div installLockPollMs)
  while true:
    if createLockFile(result.path, result.token):
      result.ok = true
      return
    if takeStaleLock(result.path, lockStaleMs):
      continue
    if waitsLeft <= 0:
      result.error = "cannot install skill plugin: another process holds " &
        result.path & " (gave up after " & $lockWaitMs & "ms)"
      return
    dec waitsLeft
    sleep(installLockPollMs)

proc targetFromSkillCache*(target, home, name: string): bool =
  ## S25: true when the installed `<name>.so` matches a cached build of the
  ## same skill. A previous skill install always matches one
  ## `skills-compiled/<name>-<hash>.so` entry; a hand-written plugin matches
  ## none. Best-effort reads: an unreadable target or cache means "not from
  ## cache", which is the safe refusal side.
  try:
    if not fileExists(target):
      return false
    let want = readFile(target)
    # Sanitize exactly like skillCachePath does (skillName): the cache stem
    # drops everything but alnum/-/_ — and glob metacharacters with it — so
    # the raw name must never reach the pattern.
    let stem = skillName(%*{"name": name})
    for path in walkFiles(home / "skills-compiled" / (stem & "-*.so")):
      try:
        if readFile(path) == want:
          return true
      except IOError, OSError:
        discard
    false
  except OSError:
    false

proc contentHashHex(bytes: string): string =
  ## FNV-1a 64 of the installed bytes, hex. Provenance binding, not a
  ## security boundary (anyone who can write the marker can recompute
  ## it): what it proves is that the bytes AT the target are the bytes
  ## our install published, which a leftover or empty marker cannot.
  const offsetBasis = 0xcbf29ce484222325'u64
  const prime = 0x100000001b3'u64
  var h = offsetBasis
  for c in bytes:
    h = h xor uint64(uint8(c))
    h = h * prime
  result = h.toHex(16)

proc installMarkerPath*(pluginsDir, name: string): string =
  ## `<plugins>/<name>.so.skill`: written by our installs under the lock,
  ## so provenance survives pruneSkillCache evictions (the HIGH OCR finding:
  ## the cache entry proving an install was ours is exactly what S24 evicts).
  ## Its content is the hash of the installed `.so` bytes (OCR INST):
  ## existence alone proved nothing once a marker outlived the library
  ## it was written for.
  pluginsDir / (name & ".so.skill")

proc installedBySkill*(target, home, pluginsDir, name: string): bool =
  ## True when the installed `<name>.so` came from a skill install: the
  ## marker beside the target hashes to exactly the target's current
  ## bytes, or — for installs predating markers (their markers hold a
  ## manifest hash, which cannot match content) — the target matches
  ## a cached build. A hand-written plugin matches neither, even with
  ## a leftover marker beside it. A marker mismatch falls through to
  ## the cache check rather than trusting the marker: the safe side
  ## for a legit legacy install whose cache entry survives, and a
  ## refusal (safe) when it does not.
  let marker = installMarkerPath(pluginsDir, name)
  if fileExists(marker):
    try:
      if readFile(marker).strip() == contentHashHex(readFile(target)):
        return true
    except IOError, OSError:
      discard
  targetFromSkillCache(target, home, name)

proc holdsSameContent(target, source: string): bool =
  ## True when the target already carries exactly this library: the cheap
  ## path that must not take the lock at all.
  fileExists(target) and readFile(target) == readFile(source)

proc installCompiledSkill*(manifest: JsonNode, home, workDir: string,
                           nimExe: string = "", timeoutMs: int = 60_000):
    SkillInstallResult =
  ## Compile (or reuse the cache) and install into the plugin channel.
  ## A refused or failed compile touches nothing. Path stems equal the
  ## manifest name because the worker route resolves by manifest name.
  var graph: SkillGraph
  try:
    graph = validateSkillGraph(manifest)
  except SkillGraphError as exc:
    return SkillInstallResult(error: exc.msg)

  let compiled = compileOrLoadSkill(manifest, home, workDir, nimExe, timeoutMs)
  if not compiled.ok:
    return SkillInstallResult(error: compiled.error)

  let pluginsDir = home / "plugins"
  let target = pluginsDir / (graph.name & ".so")
  var locked = false
  var lockPath = ""
  var lockToken = ""
  try:
    createDir(pluginsDir)
    # A hit that is already installed is not a write: no lock, no copy.
    if holdsSameContent(target, compiled.soPath):
      return SkillInstallResult(ok: true, soPath: target,
        recentlyCompiled: compiled.recentlyCompiled, replaced: false)
    # S25: never silently overwrite a hand-written plugin. A previous skill
    # install carries the marker (or, pre-marker, matches a cached build)
    # and may be replaced; anything else is a manual file and refuses.
    if fileExists(target) and
        not installedBySkill(target, home, pluginsDir, graph.name):
      return SkillInstallResult(error: "cannot install skill '" & graph.name &
        "': plugins/" & graph.name &
        ".so already exists and did not come from the skill cache" &
        " (manual plugin with the same name)")

    let lock = acquireInstallLock(pluginsDir, graph.name,
      installLockWaitMs, installLockStaleMs)
    lockPath = lock.path
    lockToken = lock.token
    if not lock.ok:
      return SkillInstallResult(error: lock.error)
    locked = true

    # Re-check under the lock: the process we waited for may have just
    # published exactly this library, which makes this a no-op, not a
    # replacement.
    if holdsSameContent(target, compiled.soPath):
      return SkillInstallResult(ok: true, soPath: target,
        recentlyCompiled: compiled.recentlyCompiled, replaced: false)
    if fileExists(target) and
        not installedBySkill(target, home, pluginsDir, graph.name):
      return SkillInstallResult(error: "cannot install skill '" & graph.name &
        "': plugins/" & graph.name &
        ".so already exists and did not come from the skill cache" &
        " (manual plugin with the same name)")
    let replaced = fileExists(target)
    publishArtifact(compiled.soPath, target)
    # Record provenance beside the target, under the same lock: the
    # marker hashes the bytes just published, so a future upgrade
    # checks the target against its own marker and pruning the cache
    # entry can never turn a self-upgrade into a refusal — while a
    # library the user later replaces by hand no longer matches it.
    # Best-effort: the copy above already succeeded, so a marker
    # failure degrades to the cache fallback instead of failing.
    try:
      writeFile(installMarkerPath(pluginsDir, graph.name),
        contentHashHex(readFile(target)))
    except IOError, OSError:
      discard
    return SkillInstallResult(ok: true, soPath: target,
      recentlyCompiled: compiled.recentlyCompiled, replaced: replaced)
  except IOError, OSError:
    return SkillInstallResult(
      error: "cannot install skill plugin: " & getCurrentExceptionMsg())
  finally:
    if locked:
      dropLockFile(lockPath, lockToken)
