## Skill install (T5): a compiled skill joins the worker plugin channel.
##
## Installing copies the cached .so into `<home>/plugins/<manifest name>.so`
## — the one directory `pluginRunHeadless` and the worker resolver read —
## so a compiled skill runs headless with the same code path a hand-written
## plugin worker uses. The path stem MUST equal the manifest name: the
## worker route resolves `<home>/plugins/<name>.so` from the manifest name.
##
## Process lifetime is the plugin contract: replacing a file already
## mapped by a running process does not take effect until restart, which
## is why the result reports `replaced`.

import std/json
import std/os
import std/osproc
import std/strutils
import std/unittest

import ../src/dashboard
import ../src/delegate
import ../src/graph/inventory
import ../src/graph/plugins
import ../src/graph/registry
import ../src/graph/skillcache
import ../src/graph/skillinstall
import ../src/loop  # LlmClient, Observer
import ../src/skills
import ../src/supervisor
import ../src/triage
import ../src/wire
import ../src/worker_plugin
import ../src/workers

proc manifest(promptText = "Summarize: {{message}}"): JsonNode =
  %*{
    "name": "skillsum",
    "abi": 1,
    "nodes": [
      {"name": "summarize", "kind": "llm", "inKeys": ["message"],
       "outKey": "reply", "needs": ["llm"], "prompt": promptText}
    ]
  }

proc freshHome(tag: string): string =
  result = getTempDir() / ("waku-skillinstall-" & tag)
  if dirExists(result):
    removeDir(result)
  createDir(result)

suite "skill install":

  test "installs a compiled skill into the plugin channel":
    let home = freshHome("ok")
    let res = installCompiledSkill(manifest(), home, home / "build")
    assert res.ok, "install failed: " & res.error
    assert res.recentlyCompiled
    assert not res.replaced
    assert res.soPath == home / "plugins" / "skillsum.so"
    assert fileExists(res.soPath)
    removeDir(home)

  test "an installed skill runs headless through the worker path":
    let home = freshHome("headless")
    let res = installCompiledSkill(manifest(), home, home / "build")
    assert res.ok, "install failed: " & res.error
    var seenReq: JsonNode
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      seenReq = req
      %*{"stop_reason": "end_turn", "usage": {"in": 4, "out": 2},
         "content": [{"type": "text", "text": "resumen"}]},
      stream: nil)
    let state = pluginRunHeadless(home, "skillsum", "texto largo", "m", "",
      client)
    assert state["reply"].getStr() == "resumen"
    # Generated llm calls carry a bounded reasoning budget (S15):
    # a reasoning model can think, but capped at 1024 of the 4096
    # ceiling (headroom for long step output, not a target), so it
    # cannot burn the node's whole budget and emit no text.
    assert seenReq["reasoning"]["max_tokens"].getInt() == 1024
    assert not seenReq["reasoning"].hasKey("enabled")
    assert seenReq["max_tokens"].getInt() == 4096
    assert state["usage"]["in"].getInt() == 4
    removeDir(home)

  test "an installed skill is worker-eligible by construction":
    let home = freshHome("eligible")
    let res = installCompiledSkill(manifest(), home, home / "build")
    assert res.ok
    var host = nullHostFns()
    let plugin = loadPlugin(res.soPath, addr host)
    assert plugin.name == "skillsum"
    assert pluginWorkerEligible(plugin.nodes)
    removeDir(home)

  test "reinstalling the same graph is a cache hit, not a replacement":
    let home = freshHome("same")
    let first = installCompiledSkill(manifest(), home, home / "build")
    assert first.ok and first.recentlyCompiled and not first.replaced
    let second = installCompiledSkill(manifest(), home, home / "build")
    assert second.ok
    assert not second.recentlyCompiled
    assert not second.replaced
    removeDir(home)

  test "reinstalling a changed graph replaces the file and says so":
    let home = freshHome("changed")
    let first = installCompiledSkill(manifest(), home, home / "build")
    assert first.ok and not first.replaced
    let before = readFile(first.soPath)
    let second = installCompiledSkill(
      manifest("Other prompt: {{message}}"), home, home / "build")
    assert second.ok
    assert second.recentlyCompiled
    assert second.replaced
    assert second.soPath == first.soPath
    assert readFile(second.soPath) != before
    removeDir(home)

  test "an invalid graph installs nothing and touches no plugin":
    let home = freshHome("invalid")
    createDir(home / "plugins")
    writeFile(home / "plugins" / "other.so", "not a library, just a file")
    var bad = manifest()
    bad["nodes"][0]["kind"] = %"tool"
    let res = installCompiledSkill(bad, home, home / "build")
    assert not res.ok
    assert res.soPath == ""
    assert not fileExists(home / "plugins" / "skillsum.so")
    # The neighbour is untouched: a refused skill never disturbs the set.
    assert readFile(home / "plugins" / "other.so") == "not a library, just a file"
    removeDir(home)

  test "the cache keeps the old version after a replacement":
    let home = freshHome("history")
    let first = installCompiledSkill(manifest(), home, home / "build")
    let oldCached = skillCachePath(home, manifest())
    assert fileExists(oldCached)
    discard installCompiledSkill(
      manifest("Changed: {{message}}"), home, home / "build")
    # The plugin channel holds one file per name; the cache still holds
    # every compiled version, so nothing is lost by the replacement.
    assert fileExists(oldCached)
    assert skillCachePath(home, manifest("Changed: {{message}}")) != oldCached
    assert fileExists(skillCachePath(home, manifest("Changed: {{message}}")))
    assert first.ok
    removeDir(home)

proc scriptedTextClient(text: string): LlmClient =
  ## A client answering every call with one text block (usage included,
  ## like the other scripted clients in the suite).
  LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
    %*{"stop_reason": "end_turn", "usage": {"in": 4, "out": 2},
       "content": [{"type": "text", "text": text}]},
    stream: nil)

suite "skill approve to triage pipeline":
  # The use case, end to end: a human approves a compiled skill on the
  # dashboard, and the very next triage turn can offer and run it — no
  # restart, no new agent build. One real compile (this suite's
  # manifest), then scripted clients only: the gate answers
  # `plugin:skillsum`, the delegate seam spawns through a fake runner
  # standing in for the child process, and the child side is the real
  # `pluginRunHeadless` over the installed `.so`.
  #
  # Placed last on purpose: loading `skillsum` into the process-wide
  # registries is process lifetime, and no earlier pin in this binary
  # may observe it.

  test "a freshly approved skill is offered by triage and answers through its plugin":
    let home = freshHome("e2e")
    # (a) The installer's own contract: compile and land in the plugin
    # channel.
    let installed = installCompiledSkill(manifest(), home, home / "build")
    assert installed.ok, "install failed: " & installed.error
    assert installed.recentlyCompiled
    assert not installed.replaced
    assert installed.soPath == home / "plugins" / "skillsum.so"
    assert fileExists(installed.soPath)
    # (b) The dashboard approve path as production runs it:
    # `skillGraphApprove` installs (a cache hit after (a), so no second
    # compile), hot-registers the chart, and must leave the skill
    # loaded in the parent registry too.
    var d = DashboardDeps(home: home)
    let approved = skillGraphApprove(d, %*{"graph": $manifest()})
    assert approved["ok"].getBool(), approved["error"].getStr()
    assert approved["plugin_path"].getStr() ==
      home / "plugins" / "skillsum.so"
    assert not approved["replaced"].getBool()
    # (c) The binder's view, built exactly as `bindTriageTurn` builds
    # it. The chart leg already lists the skill (hot registration);
    # the roster gate is the leg that needs the loaded manifest.
    let entries = inventoryEntries(workflowNames(),
      skillStatusesFor(home, bundledSkillDirs()))
    let inv = inventoryFind(entries, "plugin:skillsum")
    assert not inv.isNil and inv.jget("installed").getBool(),
      "the approved skill is not in the inventory"
    let roster = agentRoster(entries)
    assert "plugin:skillsum" in roster,
      "plugin:skillsum missing from roster: " & $roster
    # (d) Execution leg: triage classifies to the plugin route and the
    # delegate seam runs the real installed plugin headless.
    resetTriageFailState()
    let classify = scriptedTextClient(
      """{"route":"plugin:skillsum","reason":"texto largo"}""")
    let pluginClient = scriptedTextClient("resumen")
    var argvSeen: seq[seq[string]] = @[]
    let fakeRunner: WorkerRunner = proc(argv: seq[string],
        stdinText: string, timeoutSec: int):
        tuple[res: ProcResult, pid: int] {.closure.} =
      argvSeen.add(argv)
      let task = parseJson(stdinText.strip())
      let run = pluginTaskRunner(home, "skillsum", stdinText, "m", "",
        pluginClient)
      let lines = runPluginWorker("plugin:skillsum", task, run)
      var stdout = ""
      for line in lines:
        stdout.add($line & "\n")
      (res: ProcResult(timedOut: false, code: 0, stdout: stdout,
        stderr: ""), pid: 7)
    let seam = liveDelegateFor(roster, "waku",
      proc(): string = "t_e2e", fakeRunner,
      extra = pluginWorkerNames(roster))
    assert not seam.isNil
    var fullRan = false
    var trace: seq[tuple[kind: string, ev: JsonNode]] = @[]
    let observer: Observer = proc(kind: string, ev: JsonNode) {.closure.} =
      trace.add((kind: kind, ev: ev))
    let turn = triageGraphTurn(classify, "mini", home,
      proc(st: JsonNode, n: Observer, strm: bool): LoopResult =
        fullRan = true
        LoopResult(reply: "full loop ran", toolCalls: @[], iterations: 1),
      agents = roster, delegateFn = seam)
    let (answered, res) = turn("texto largo", observer, false)
    assert answered
    assert res.reply == "resumen", res.reply
    assert not fullRan, "the plain loop ran behind the plugin route"
    assert argvSeen == @[@["waku", "--role", "worker", "--agent",
      "plugin:skillsum"]]
    var sawRoute = false
    var sawDelegation = false
    for (kind, ev) in trace:
      if kind == "triage" and
          ev.jget("route").getStr() == "plugin:skillsum":
        sawRoute = true
      if kind == "delegation" and
          ev.jget("target").getStr() == "plugin:skillsum":
        sawDelegation = true
    assert sawRoute, "no triage route event for plugin:skillsum"
    assert sawDelegation, "no delegation trace event for plugin:skillsum"
    removeDir(home)
