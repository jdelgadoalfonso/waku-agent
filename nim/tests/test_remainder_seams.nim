## Slice 10 (OCR T13) remainder seams — tests for the two members
## whose fix introduces the seam they exercise, so this file is
## compile-RED before the fix by construction (the pgvector
## precedent in slice 1): the holder-token install lock (INST) and
## the host-scope getter/restore (GLOBALSCOPE). Behaviour once
## green is pinned here; the pre-fix RED is the absent seam.

import std/os
import std/times
import std/unittest

import ../src/graph/hostfns
import ../src/graph/skillinstall
import ../src/loop
import ../src/tools
import ../src/worker_plugin

proc freshDir(tag: string): string =
  result = getTempDir() / ("waku-remainder-seams-" & tag)
  if dirExists(result):
    removeDir(result)
  createDir(result)

suite "INST holder-token install lock":
  test "a held lock carries its owner's token and only it releases":
    let dir = freshDir("lock")
    let (ok, path, token, err) = acquireInstallLock(dir, "demo", 100, 60_000)
    assert ok, err
    check token.len > 0
    check readFile(path) == token
    # A blind release (wrong token) must not free someone else's lock.
    dropLockFile(path, "not-the-owner")
    check fileExists(path)
    dropLockFile(path, token)
    check not fileExists(path)
    removeDir(dir)

  test "a stale-taken-over holder cannot release its successor's lock":
    let dir = freshDir("lockrace")
    let (okA, path, tokenA, _) = acquireInstallLock(dir, "demo", 100, 60_000)
    check okA
    # Simulate the race: A looks stale, B takes over (deletes A's
    # file, creates its own), then A finally releases.
    let (okB, _, tokenB, _) = acquireInstallLock(dir, "demo", 100, 60_000)
    # B cannot acquire while A holds: prove the wait instead.
    check not okB
    removeFile(path)
    writeFile(path, "successor-token")
    discard tokenB
    dropLockFile(path, tokenA)
    check fileExists(path)
    check readFile(path) == "successor-token"
    removeDir(dir)

  test "a stale lock is taken over and carries the new token":
    let dir = freshDir("lockstale")
    let path = dir / "demo.lock"
    writeFile(path, "dead-owner-token")
    setLastModificationTime(path,
      getTime() - initDuration(milliseconds = 120_000))
    let (ok, gotPath, token, err) = acquireInstallLock(dir, "demo", 500, 60_000)
    assert ok, err
    check gotPath == path
    check readFile(path) == token and token != "dead-owner-token"
    dropLockFile(path, token)
    check not fileExists(path)
    removeDir(dir)

suite "GLOBALSCOPE host scope install/restore":
  test "hostFns builds a table without installing its scope":
    let dir = freshDir("scope")
    let scope = newHostScope(LlmClient(), ToolRegistry(), "m")
    discard hostFns(scope)
    assert activeHostScope().isNil,
      "hostFns() installed its scope as a side effect"
    installHostScope(scope)
    check activeHostScope() == scope
    installHostScope(nil)
    removeDir(dir)

  test "newHostTable still installs (the startup seam)":
    discard newHostTable(LlmClient(), ToolRegistry(), "startup")
    check not activeHostScope().isNil
    check activeHostScope().defaultModel == "startup"
    installHostScope(nil)

  test "a failed plugin run restores the incumbent scope":
    let dir = freshDir("scoperestore")
    let incumbent = newHostScope(LlmClient(), ToolRegistry(), "incumbent")
    installHostScope(incumbent)
    var raised = false
    try:
      discard pluginRunHeadless(dir, "ghost", "echo hi", "m", "", LlmClient())
    except CatchableError:
      raised = true
    assert raised, "a ghost plugin must raise (load failure)"
    assert activeHostScope() == incumbent,
      "the worker scope clobbered the process-global scope"
    installHostScope(nil)
    removeDir(dir)
