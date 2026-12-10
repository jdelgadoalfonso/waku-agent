## `self_inventory` tool pins: the chat's honest answer to "what do
## you have?" — skills with their compiled state, executable graphs,
## and the memory store by name, re-read live on every call. Offline:
## a temp home with fixture skills, env vars set/unset around the
## store cases, no sockets (the store is reported by name only; no
## client is built).

import std/[json, os, strutils, unittest]

import ../src/config
import ../src/selfinventory
import ../src/tools

proc writeSkill(home, name: string) =
  let dir = home / "skills" / name
  createDir(dir)
  writeFile(dir / "SKILL.md",
    "---\nname: " & name & "\ndescription: Fixture skill " & name &
    " for the inventory pins.\n---\n\n# " & name & "\n\nDo the fixture thing.\n")

proc inventoryHome(): string =
  result = getTempDir() / "waku-selfinv"
  if dirExists(result):
    removeDir(result)
  createDir(result)
  writeSkill(result, "plain")
  writeSkill(result, "demo")
  # `demo` is installed: the `.so` file is the whole signal (S15).
  createDir(result / "plugins")
  writeFile(result / "plugins" / "demo.so", "")

proc callTool(tool: Tool, args: JsonNode = newJObject()): string =
  tool.fn(args)

suite "self_inventory":
  test "skills with states, builtin graphs, sqlite store, brain absent":
    let home = inventoryHome()
    let tool = makeSelfInventoryTool(home, Settings(semanticStore: "sqlite"))
    let text = callTool(tool)
    check "Skills (2):" in text
    check "- plain — text skill (not compiled)" in text
    check "- demo — compiled plugin (installed)" in text
    # Builtin topologies are in the binary whether routed to or not.
    check "triage" in text
    check "gather" in text
    check "- plugin:demo" in text
    check "Memory store: sqlite" in text
    check "Brain (Engram over MCP): not connected" in text
    removeDir(home)

  test "zep is named only with its key, and the fallback says so":
    let home = inventoryHome()
    defer: removeDir(home)
    let tool = makeSelfInventoryTool(home, Settings(semanticStore: "zep"))
    putEnv("ZEP_API_KEY", "fixture-key-never-printed")
    defer: putEnv("ZEP_API_KEY", "")
    let withKey = callTool(tool)
    check "Memory store: zep" in withKey
    check "fixture-key-never-printed" notin withKey
    putEnv("ZEP_API_KEY", "")
    let without = callTool(tool)
    check "Memory store: sqlite" in without
    check "fell back to sqlite" in without

  test "every store branch names itself or falls back honestly":
    # The mirror in selfinventory.nim must track factStoreFor
    # (app.nim) branch by branch, or the chat misreports its store.
    let home = inventoryHome()
    defer: removeDir(home)
    let clearEnvs = proc() =
      for name in ["MEM0_API_KEY", "ZEP_API_KEY", "DATABASE_URL",
          "OPENAI_API_KEY", "WAKU_LANGMEM_POSTGRES"]:
        putEnv(name, "")
    defer: clearEnvs()
    clearEnvs()
    let named = proc(store: string): string =
      makeSelfInventoryTool(home, Settings(semanticStore: store)).fn(%*{})
    putEnv("MEM0_API_KEY", "k")
    check "Memory store: mem0" in named("mem0")
    putEnv("MEM0_API_KEY", "")
    check "Memory store: sqlite" in named("mem0")
    check "fell back to sqlite" in named("mem0")
    putEnv("DATABASE_URL", "postgres://fixture")
    check "Memory store: sqlite" in named("postgres")
    putEnv("OPENAI_API_KEY", "k")
    check "Memory store: postgres" in named("postgres")
    check "Memory store: langmem" in named("langmem")
    putEnv("WAKU_LANGMEM_POSTGRES", "postgres://fixture")
    check "Memory store: langmem-pg" in named("langmem")
    putEnv("OPENAI_API_KEY", "")
    check "Memory store: sqlite" in named("langmem")
    check "fell back to sqlite" in named("langmem")

  test "an MCP-connected brain is reported connected":
    let home = inventoryHome()
    defer: removeDir(home)
    let brain = Tool(name: "engram_mem_search", description: "fake")
    let tool = makeSelfInventoryTool(home, Settings(semanticStore: "sqlite"),
      mcpTools = @[brain])
    check "Brain (Engram over MCP): connected" in callTool(tool)

  test "an empty home says none, and a section filter scopes the reply":
    let home = getTempDir() / "waku-selfinv-empty"
    if dirExists(home):
      removeDir(home)
    createDir(home)
    defer: removeDir(home)
    let tool = makeSelfInventoryTool(home, Settings(semanticStore: "sqlite"))
    let text = callTool(tool)
    check "Skills (0):" in text
    check "(none)" in text
    let storesOnly = callTool(tool, %*{"section": "stores"})
    check "Memory store: sqlite" in storesOnly
    check "Skills (" notin storesOnly

  test "the registry shape is read-only and argument-free":
    let home = inventoryHome()
    defer: removeDir(home)
    let tool = makeSelfInventoryTool(home, Settings(semanticStore: "sqlite"))
    check tool.name == "self_inventory"
    check tool.inputSchema["required"].len == 0
