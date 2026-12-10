## `self_inventory`: the chat's honest answer to "what do you have?"
##
## One read-only tool that enumerates, live on every call, the three
## things a user can ask about: the skills on disk and whether each is
## compiled to a plugin, the executable graphs (builtins, loaded
## plugins, installed skills), and which memory store holds the facts
## — by name only, never a key or URL. Nothing is captured at registry
## build time beyond `home`/`settings`/the connected MCP tool list, so
## a Connections save or a freshly installed skill is seen on the next
## call, not the next restart.

import std/[json, os, sequtils, strutils]

import ./config
import ./graph/inventory
import ./graph/registry
import ./skills
import ./tools

proc installedHere(home, name: string): bool =
  ## The installed signal (S15), mirrored from `installedSkill`
  ## (`memory_live.nim`): the `.so` file's existence is the whole
  ## verdict. Importing `memory_live` here would cycle
  ## (memory_live -> app -> registry -> this file), so the one-line
  ## check is restated; keep it in step with `installedSkill`.
  fileExists(home / "plugins" / (name & ".so"))

proc storeNameFor(settings: Settings): string =
  ## Which fact store answers, by name only. Mirrors the selection in
  ## `factStoreFor` (`app.nim`) — keys are only ever length-checked,
  ## never returned — without importing `app` (app -> registry -> this
  ## file would cycle). A configured-but-unkeyed backend says it fell
  ## back to sqlite, exactly like the selector's own stderr line.
  case settings.semanticStore
  of "mem0":
    if envOrDefault("MEM0_API_KEY", "").len > 0:
      return "mem0"
    return "sqlite (configured mem0, no MEM0_API_KEY — fell back to sqlite)"
  of "zep":
    if envOrDefault("ZEP_API_KEY", "").len > 0:
      return "zep"
    return "sqlite (configured zep, no ZEP_API_KEY — fell back to sqlite)"
  of "postgres":
    if envOrDefault("DATABASE_URL", "").len > 0 and
        envOrDefault("OPENAI_API_KEY", "").len > 0:
      return "postgres"
    return "sqlite (configured postgres, DATABASE_URL or OPENAI_API_KEY " &
      "empty — fell back to sqlite)"
  of "langmem":
    if envOrDefault("OPENAI_API_KEY", "").len > 0:
      if envOrDefault("WAKU_LANGMEM_POSTGRES", "").len > 0:
        return "langmem-pg"
      return "langmem"
    return "sqlite (configured langmem, no OPENAI_API_KEY — fell back to sqlite)"
  else:
    return "sqlite"

proc selfInventoryText(home: string, settings: Settings,
    mcpTools: seq[Tool], bundled: seq[string], section: string): string =
  ## The inventory, recomputed from disk/env right now. `section`
  ## scopes it ("skills", "graphs", "memory"/"stores"); anything else
  ## (including the default empty) reports all three.
  let wantSkills = section in ["", "all", "skills"]
  let wantGraphs = section in ["", "all", "graphs"]
  let wantMemory = section in ["", "all", "memory", "stores", "store"]
  var lines: seq[string] = @[]
  var statuses: seq[SkillStatus] = @[]
  if wantSkills or wantGraphs:
    for info in listDistribSkills(home, bundled):
      statuses.add((name: info.name,
        installed: installedHere(home, info.name)))
  if wantSkills:
    lines.add("Skills (" & $statuses.len & "):")
    if statuses.len == 0:
      lines.add("- (none)")
    for s in statuses:
      if s.installed:
        lines.add("- " & s.name & " — compiled plugin (installed)")
      else:
        lines.add("- " & s.name & " — text skill (not compiled)")
  if wantGraphs:
    # Every builtin topology is listed whether triage routing is
    # enabled or not: the rows carry their source, so "builtin" never
    # masquerades as "currently routed to".
    let entries = inventoryEntries(workflowNames(), statuses)
    lines.add("Graphs (" & $entries.len & "):")
    if entries.len == 0:
      lines.add("- (none)")
    for e in entries:
      var line = "- " & e["name"].getStr() & " — " & e["kind"].getStr() &
        " (" & e["source"].getStr() & ")"
      let purpose = e["when_to_use"].getStr()
      if purpose.len > 0:
        line.add(" — " & purpose)
      lines.add(line)
  if wantMemory:
    lines.add("Memory:")
    lines.add("- Memory store: " & storeNameFor(settings))
    let brainConnected = mcpTools.anyIt(it.name == "engram_mem_search")
    lines.add("- Brain (Engram over MCP): " &
      (if brainConnected: "connected" else: "not connected"))
  lines.join("\n")

proc makeSelfInventoryTool*(home: string, settings: Settings,
    mcpTools: seq[Tool] = @[], bundled: seq[string] = @[]): Tool =
  ## Registry wiring for `self_inventory`. `mcpTools` is the
  ## already-connected MCP list the registry was built with (the brain
  ## line reads its presence, never calls it); `bundled` defaults to
  ## empty at this seam and the registry passes `bundledSkillDirs()`.
  let capturedTools = mcpTools
  let capturedBundled = bundled
  Tool(name: "self_inventory",
    description: "Report what this assistant itself has available: the " &
      "skills on disk and whether each is compiled to a plugin, the " &
      "executable graphs it can run, and which memory store holds its " &
      "facts (named only, never keys). Read-only; re-reads live state " &
      "on every call. Use whenever the user asks what skills, graphs, " &
      "tools or memory you have, or what you can do — then answer from " &
      "this output and never guess.",
    inputSchema: %*{"type": "object",
      "properties": {
        "section": {"type": "string",
          "description": "which section to include: all (default), skills, graphs, or memory"}},
      "required": []},
    fn: proc(args: JsonNode): string =
      selfInventoryText(home, settings, capturedTools, capturedBundled,
        strArg(args, "section").strip().toLowerAscii()))
