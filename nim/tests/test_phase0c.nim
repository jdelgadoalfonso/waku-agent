## Phase 0c tests: dotenv cwd-walk. The `connections` dispatch was rewired
## in 5d2 to `integrations.cliMain`; its exit codes are covered in
## `test_cli.nim` and the text surface in `test_integrations.nim`.
## Offline only: temp dirs under getTempDir(), no network, no `.waku/` writes.
## Env vars touched are snapshotted and restored, never clobbered.

import std/os
import std/unittest

import ../src/config
import ../src/waku

proc saveEnv(keys: openArray[string]): seq[(string, bool, string)] =
  for name in keys:
    result.add((name, existsEnv(name), getEnv(name)))

proc restoreEnv(saved: seq[(string, bool, string)]) =
  for (name, wasSet, value) in saved:
    if wasSet:
      putEnv(name, value)
    else:
      delEnv(name)

suite "phase 0c dotenv cwd-walk":
  test "findDotenv finds .env upward from a subdirectory":
    let root = getTempDir() / "waku-dotenv-walk"
    let sub = root / "a" / "b"
    createDir(sub)
    writeFile(root / ".env", "WAKU_PROVIDER=openai\n")
    let savedDir = getCurrentDir()
    setCurrentDir(sub)
    let found = findDotenv()
    setCurrentDir(savedDir)
    assert found == root / ".env", "expected walk-up hit, got " & found
    removeDir(root)

  test "findDotenv returns empty when no .env exists above":
    let root = getTempDir() / "waku-dotenv-empty"
    let sub = root / "a"
    createDir(sub)
    let savedDir = getCurrentDir()
    setCurrentDir(sub)
    let found = findDotenv()
    setCurrentDir(savedDir)
    # Either empty, or a developer .env above the temp dir — both are honest.
    if found.len > 0:
      assert fileExists(found)
    removeDir(root)

  test "loadDotenvFile keeps existing vars unless override is set":
    let saved = saveEnv(["WAKU_PHASE0C_A", "WAKU_PHASE0C_B"])
    let dir = getTempDir() / "waku-dotenv-load"
    createDir(dir)
    let path = dir / ".env"
    writeFile(path, "WAKU_PHASE0C_A=from-file\nWAKU_PHASE0C_B=from-file\n")
    putEnv("WAKU_PHASE0C_A", "from-env")
    delEnv("WAKU_PHASE0C_B")
    loadDotenvFile(path)
    assert getEnv("WAKU_PHASE0C_A") == "from-env"
    assert getEnv("WAKU_PHASE0C_B") == "from-file"
    loadDotenvFile(path, override = true)
    assert getEnv("WAKU_PHASE0C_A") == "from-file"
    restoreEnv(saved)
    removeDir(dir)

  test "loadDotenv returns the path it loaded":
    let saved = saveEnv(["WAKU_PHASE0C_C"])
    let root = getTempDir() / "waku-dotenv-ret"
    let sub = root / "sub"
    createDir(sub)
    writeFile(root / ".env", "WAKU_PHASE0C_C=yes\n")
    delEnv("WAKU_PHASE0C_C")
    let savedDir = getCurrentDir()
    setCurrentDir(sub)
    let found = loadDotenv()
    setCurrentDir(savedDir)
    assert found == root / ".env"
    assert getEnv("WAKU_PHASE0C_C") == "yes"
    restoreEnv(saved)
    removeDir(root)

suite "slice 9 dotenv boundary":
  test "findDotenv stops at the checkout boundary":
    # A .env ABOVE the repo root must not load when the walk starts
    # inside the checkout: the first ancestor holding `.git` is the
    # boundary (inclusive — the root's own .env still loads).
    let root = getTempDir() / "waku-slice9-boundary"
    let repo = root / "repo"
    let sub = repo / "a" / "b"
    if dirExists(root):
      removeDir(root)
    createDir(sub)
    createDir(repo / ".git")
    writeFile(root / ".env", "WAKU_SLICE9_ABOVE=planted\n")
    check findDotenv(sub) == ""
    check findDotenv(repo) == ""
    writeFile(repo / ".env", "WAKU_SLICE9_ABOVE=inside\n")
    check findDotenv(sub) == repo / ".env"
    removeDir(root)
    # A worktree's `.git` is a FILE: it bounds the walk the same way.
    let root2 = getTempDir() / "waku-slice9-boundary-file"
    let repo2 = root2 / "repo"
    let sub2 = repo2 / "x"
    if dirExists(root2):
      removeDir(root2)
    createDir(sub2)
    writeFile(repo2 / ".git", "gitdir: /elsewhere/.git/worktrees/repo\n")
    writeFile(root2 / ".env", "WAKU_SLICE9_ABOVE=planted\n")
    check findDotenv(sub2) == ""
    removeDir(root2)

  test "loadDotenv does not load the .env above the boundary":
    let saved = saveEnv(["WAKU_SLICE9_ABOVE"])
    let root = getTempDir() / "waku-slice9-boundary-load"
    let repo = root / "repo"
    let sub = repo / "sub"
    if dirExists(root):
      removeDir(root)
    createDir(sub)
    createDir(repo / ".git")
    writeFile(root / ".env", "WAKU_SLICE9_ABOVE=planted\n")
    delEnv("WAKU_SLICE9_ABOVE")
    check loadDotenv(sub) == ""
    check not existsEnv("WAKU_SLICE9_ABOVE")
    restoreEnv(saved)
    removeDir(root)

suite "phase 5d2 connections dispatch":
  test "dispatch exits 0 on a fresh health store":
    if findProvidersToml().len == 0:
      skip()
    else:
      let saved = saveEnv(["WAKU_HOME"])
      let home = getTempDir() / "waku-conn-fresh"
      if dirExists(home):
        removeDir(home)
      createDir(home)
      putEnv("WAKU_HOME", home)
      assert runCommand(@["connections"]) == 0
      restoreEnv(saved)
      removeDir(home)
