## Skill Nim template generator (T2): validated SkillGraph → Nim source.
##
## The generator produces a complete .nim file that compiles to a .so
## with the plugin ABI v1. The LLM never writes Nim — only the JSON
## manifest changes between skills. This test pins the generated code
## structure and the prompt interpolation logic.

import std/json
import std/os
import std/osproc
import std/strutils
import std/unittest

import ../src/graph/skillgraph
import ../src/graph/skillgen
import ../src/graph/skilldistill
import ../src/graph/plugins
import ../src/worker_plugin
import ../src/loop  # LlmClient
import ../src/graph/engine
import ../src/graph/hostfns
import ../src/tools  # ToolRegistry
import ../src/workertools  # buildWorkerTools (S16 execution pin)
import ../src/wire  # jget

proc validGraph(): SkillGraph =
  validateSkillGraph(%*{
    "name": "summarize",
    "abi": 1,
    "nodes": [
      {"name": "summarize", "kind": "llm", "inKeys": ["message"],
       "outKey": "reply", "needs": ["llm"],
       "prompt": "Summarize: {{message}}"}
    ]
  })

suite "skill Nim generator":

  test "generates valid Nim source for a single llm node":
    let source = generateSkillNim(validGraph())
    assert source.contains("waku_plugin_abi_version")
    assert source.contains("waku_plugin_init")
    assert source.contains("waku_plugin_describe")
    assert source.contains("waku_plugin_node_run")
    assert source.contains("waku_plugin_string_free")
    assert source.contains("\"summarize\"")
    assert source.contains("Summarize: {{message}}")

  test "generates manifest without prompt field":
    let source = generateSkillNim(validGraph())
    # The describe manifest should not contain the prompt field
    # (prompt is internal to node_run, not part of the plugin ABI)
    let describeStart = source.find("waku_plugin_describe")
    let describeEnd = source.find("waku_plugin_node_run")
    let describeSection = source[describeStart ..< describeEnd]
    assert not describeSection.contains("\"prompt\"")

  test "the describe manifest carries tasks and still omits prompts":
    # S2: `tasks` is card data, not internals — it travels verbatim in the
    # manifest the compiled .so describes, while the prompt stays inside
    # node_run. This is the manifest the loader reads tasks from (S3).
    let graph = validateSkillGraph(%*{
      "name": "tagged",
      "abi": 1,
      "tasks": ["research", "brief"],
      "nodes": [
        {"name": "answer", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Answer: {{message}}"}
      ]
    })
    let source = generateSkillNim(graph)
    let describeStart = source.find("waku_plugin_describe")
    let describeEnd = source.find("waku_plugin_node_run")
    let describeSection = source[describeStart ..< describeEnd]
    assert describeSection.contains("tasks")
    assert describeSection.contains("research")
    assert describeSection.contains("brief")
    assert not describeSection.contains("\"prompt\"")
    assert not describeSection.contains("Answer:")

  test "generates llm node with prompt interpolation":
    let source = generateSkillNim(validGraph())
    assert source.contains("llmComplete")
    assert source.contains("{{message}}")
    assert source.contains("\"reply\"")

  test "generates router node with route labels":
    let graph = validateSkillGraph(%*{
      "name": "branch",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"], "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["summary"],
         "needs": ["llm"],
         "routes": [{"label": "long", "dst": "translate",
                     "when": {"key": "summary", "op": "len_gt", "value": 120}},
                    {"label": "short", "dst": "END"}]},
        {"name": "translate", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"], "prompt": "Translate: {{summary}}"}
      ]
    })
    let source = generateSkillNim(graph)
    assert source.contains("long")
    assert source.contains("short")
    assert source.contains("route")
    assert source.contains("translate")

  test "generates declarative condition code per op":
    let graph = validateSkillGraph(%*{
      "name": "conds",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"], "prompt": "A: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [
           {"label": "big", "dst": "END",
            "when": {"key": "reply", "op": "len_gt", "value": 120}},
           {"label": "tiny", "dst": "END",
            "when": {"key": "reply", "op": "len_lt", "value": 10}},
           {"label": "yes", "dst": "END",
            "when": {"key": "reply", "op": "eq", "value": "yes"}},
           {"label": "err", "dst": "END",
            "when": {"key": "reply", "op": "contains", "value": "error"}},
           {"label": "other", "dst": "END"}]}
      ]
    })
    let source = generateSkillNim(graph)
    assert source.contains(".len > 120")
    assert source.contains(".len < 10")
    assert source.contains("== \"yes\"")
    assert source.contains("proc containsWord(text, word: string): bool")
    assert source.contains(
      "containsWord(state{\"reply\"}.getStr(\"\").toLowerAscii, \"error\".toLowerAscii)")
    assert not source.contains(".toLowerAscii.contains(")

  test "a no-when route emits an unconditional return at its position":
    # S2: a route without `when` is a deterministic catch-all emitted
    # as an unconditional return where it is declared, so first-match
    # wins applies uniformly and the LLM fallback is never reached.
    let graph = validateSkillGraph(%*{
      "name": "catchall",
      "abi": 1,
      "nodes": [
        {"name": "route", "kind": "router", "inKeys": ["message"],
         "outKey": "", "needs": ["llm"],
         "routes": [
           {"label": "guarded", "dst": "answer",
            "when": {"key": "message", "op": "contains",
                     "value": "cat"}},
           {"label": "fallback", "dst": "answer"}]},
        {"name": "answer", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Answer: {{message}}"}
      ]
    })
    let source = generateSkillNim(graph)
    let guardedAt = source.find("\n    if containsWord(")
    let unconditional = "\n    return okRoute(\"fallback\")\n"
    let catchAt = source.find(unconditional)
    assert guardedAt >= 0
    assert catchAt > guardedAt,
      "the no-when route is not an unconditional return after the guard"
    # The memo/fallback hand-over still comes after the declarations.
    let memoAt = source.find("if handle == routeMemoHandle")
    assert memoAt > catchAt
    assert source.contains("      return okRoute(\"guarded\")\n")

  test "compiled router contains matches whole words only":
    # S2: `contains` guards match a whole [a-z0-9]+ word, not a
    # substring. "education" must not take the "cat" branch and falls
    # to the no-when catch-all "other" with no LLM routing call;
    # "my cat naps" hits "cat" and "CATS." hits "cats"
    # (case-insensitivity preserved).
    let graph = validateSkillGraph(%*{
      "name": "wordfx",
      "abi": 1,
      "nodes": [
        {"name": "route", "kind": "router", "inKeys": ["message"],
         "outKey": "", "needs": ["llm"],
         "routes": [
           {"label": "cat", "dst": "answer",
            "when": {"key": "message", "op": "contains",
                     "value": "cat"}},
           {"label": "cats", "dst": "answer",
            "when": {"key": "message", "op": "contains",
                     "value": "cats"}},
           {"label": "other", "dst": "answer"}]},
        {"name": "answer", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Answer: {{message}}"}
      ]
    })
    let dir = getTempDir() / "waku-skillgen-wordboundary"
    createDir(dir)
    let nimFile = dir / "wordfx.nim"
    writeFile(nimFile, generateSkillNim(graph))
    let nim = findExe("nim")
    assert nim.len > 0, "nim must be on PATH"
    let soFile = dir / "wordfx.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "word-boundary skill failed to compile: " & output
    var routingCalls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      inc routingCalls
      %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
         "content": [{"type": "text", "text": "other"}]},
      stream: nil)
    let table = newHostTable(client, ToolRegistry(), "m")
    let plugin = loadPlugin(soFile, addr table[])
    assert plugin.name == "wordfx"
    var needs: seq[string] = @[]
    for decl in plugin.nodes:
      if decl.kind == "router":
        needs = decl.needs
    assert needs == @["llm"]

    let missHandle = nextHostHandle()
    beginHostCall(missHandle, %*{"message": "education"}, needs)
    let miss = callPlugin(plugin, "route", %*{"message": "education"},
      missHandle)
    endHostCall(missHandle)
    assert miss["route"].getStr() == "other"
    assert routingCalls == 0
    for (msg, expected) in [("my cat naps", "cat"), ("CATS.", "cats")]:
      let handle = nextHostHandle()
      beginHostCall(handle, %*{"message": msg}, needs)
      let got = callPlugin(plugin, "route", %*{"message": msg}, handle)
      endHostCall(handle)
      assert got["route"].getStr() == expected, $got
    assert routingCalls == 0
    removeDir(dir)

  test "compiled router takes tokenless branch as catch-all with zero fallback":
    # S2: a route without `when` is an unconditional return at its
    # declaration position. An unmatched message takes it directly
    # (zero LLM fallback calls, both calls of one router visit agree),
    # while a token-matched message still takes its guard branch.
    let graph = validateSkillGraph(%*{
      "name": "catchallfx",
      "abi": 1,
      "nodes": [
        {"name": "route", "kind": "router", "inKeys": ["message"],
         "outKey": "", "needs": ["llm"],
         "routes": [
           {"label": "cat", "dst": "answer",
            "when": {"key": "message", "op": "contains",
                     "value": "cat"}},
           {"label": "other", "dst": "answer"}]},
        {"name": "answer", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Answer: {{message}}"}
      ]
    })
    let dir = getTempDir() / "waku-skillgen-catchall"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let nimFile = dir / "catchallfx.nim"
    writeFile(nimFile, generateSkillNim(graph))
    let nim = findExe("nim")
    assert nim.len > 0, "nim must be on PATH"
    let soFile = dir / "catchallfx.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "catch-all skill failed to compile: " & output
    var routingCalls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      inc routingCalls
      %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
         "content": [{"type": "text", "text": "other"}]},
      stream: nil)
    let table = newHostTable(client, ToolRegistry(), "m")
    let plugin = loadPlugin(soFile, addr table[])
    assert plugin.name == "catchallfx"
    var needs: seq[string] = @[]
    for decl in plugin.nodes:
      if decl.kind == "router":
        needs = decl.needs
    assert needs == @["llm"]

    # Unmatched: catch-all wins without consulting the LLM, and the
    # node-fn + route-fn double call inside one visit agrees.
    let missHandle = nextHostHandle()
    beginHostCall(missHandle, %*{"message": "dogs only"}, needs)
    let missFirst = callPlugin(plugin, "route",
      %*{"message": "dogs only"}, missHandle)
    let missSecond = callPlugin(plugin, "route",
      %*{"message": "dogs only"}, missHandle)
    endHostCall(missHandle)
    assert missFirst["route"].getStr() == "other", $missFirst
    assert missSecond["route"].getStr() == "other", $missSecond
    assert routingCalls == 0,
      "the tokenless branch consulted the LLM fallback " &
        $routingCalls & " times"

    # Token-matched: the guard branch still wins, also with no LLM call.
    let hitHandle = nextHostHandle()
    beginHostCall(hitHandle, %*{"message": "my cat naps"}, needs)
    let hit = callPlugin(plugin, "route", %*{"message": "my cat naps"},
      hitHandle)
    endHostCall(hitHandle)
    assert hit["route"].getStr() == "cat", $hit
    assert routingCalls == 0
    removeDir(dir)

  test "compiled induced router uses kept tokenless branch and drops shadowed":
    # S2: routerManifestFor keeps only the first tokenless branch in
    # vote order; a later tokenless branch is shadowed by that
    # unconditional catch-all and its nodes never reach the manifest.
    proc toolEvent(name: string, args: JsonNode): JsonNode =
      %*{"type": "tool", "tool": name, "ok": true, "args": args}
    let plainRun = @[%*{"type": "llm"}]
    let dogsRun = @[%*{"type": "llm"},
      toolEvent("fetch_url", %*{"url": "u"}), %*{"type": "llm"}]
    let catsRun = @[%*{"type": "llm"},
      toolEvent("search_web", %*{"query": "x"}), %*{"type": "llm"}]
    var execs: seq[ExecutionRecord] = @[]
    for msg in ["shared words", "shared words"]:
      let (ok, r) = executionRecord("greeter", plainRun,
        replied = true, message = msg)
      assert ok
      execs.add(r)
    for msg in ["shared words", "shared words"]:
      let (ok, r) = executionRecord("greeter", dogsRun,
        replied = true, message = msg)
      assert ok
      execs.add(r)
    for msg in ["zebra shared words", "zebra shared words"]:
      let (ok, r) = executionRecord("greeter", catsRun,
        replied = true, message = msg)
      assert ok
      execs.add(r)
    let clusters = consensusClusters(execs)
    assert clusters.len == 3
    let (okM, manifest, problems) = routerManifestFor(clusters, execs)
    assert okM, $problems
    let graph = validateSkillGraph(manifest)
    let dir = getTempDir() / "waku-skillgen-dropped-branch"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let nimFile = dir / "greeter.nim"
    writeFile(nimFile, generateSkillNim(graph))
    let nim = findExe("nim")
    assert nim.len > 0, "nim must be on PATH"
    let soFile = dir / "greeter.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "induced catch-all skill failed to compile: " & output
    var routingCalls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      inc routingCalls
      %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
         "content": [{"type": "text", "text": "b2"}]},
      stream: nil)
    let table = newHostTable(client, ToolRegistry(), "m")
    let plugin = loadPlugin(soFile, addr table[])
    assert plugin.name == "greeter"
    var needs: seq[string] = @[]
    var names: seq[string] = @[]
    for decl in plugin.nodes:
      names.add(decl.name)
      if decl.kind == "router":
        needs = decl.needs
    assert "b1_tool_search_web_2" in names
    assert "b2_llm1" in names
    for name in names:
      assert not name.startsWith("b3"), $names
    assert needs == @["llm"]

    # Unmatched message takes the kept tokenless catch-all (b2), with
    # zero LLM fallback calls; the dropped branch is unreachable.
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "no guard matches"}, needs)
    let got = callPlugin(plugin, "route", %*{"message": "no guard matches"},
      handle)
    endHostCall(handle)
    assert got["route"].getStr() == "b2", $got
    assert routingCalls == 0
    let hitHandle = nextHostHandle()
    beginHostCall(hitHandle, %*{"message": "zebra"}, needs)
    let hit = callPlugin(plugin, "route", %*{"message": "zebra"}, hitHandle)
    endHostCall(hitHandle)
    assert hit["route"].getStr() == "b1", $hit
    assert routingCalls == 0
    removeDir(dir)

  test "induced router routes a both-token message to the longer guard":
    # S2: routerManifestFor declares token branches by descending token
    # length, and the generated router's first-match-wins routing picks
    # the longer guard when a message contains both "cat" and "cats".
    proc tokenToolEvent(name: string, args: JsonNode): JsonNode =
      %*{"type": "tool", "tool": name, "ok": true, "args": args}
    let catRun = @[%*{"type": "llm"},
      tokenToolEvent("search_web", %*{"query": "x"}), %*{"type": "llm"}]
    let catsRun = @[%*{"type": "llm"},
      tokenToolEvent("fetch_url", %*{"url": "u"}), %*{"type": "llm"}]
    var execs: seq[ExecutionRecord] = @[]
    for msg in ["my cat naps", "a cat runs", "the cat sits"]:
      let (ok, r) = executionRecord("greeter", catRun, replied = true,
        message = msg)
      assert ok
      execs.add(r)
    for msg in ["cats are fluffy", "tell me about cats"]:
      let (ok, r) = executionRecord("greeter", catsRun, replied = true,
        message = msg)
      assert ok
      execs.add(r)
    let clusters = consensusClusters(execs)
    assert clusters.len == 2
    let (okM, manifest, problems) = routerManifestFor(clusters, execs)
    assert okM, $problems
    let routes = manifest.jget("nodes")[0].jget("routes")
    assert routes.len == 2
    var expectedCatsLabel = ""
    for route in routes:
      if route.jget("when").jget("value").getStr() == "cats":
        expectedCatsLabel = route.jget("label").getStr()
    assert expectedCatsLabel.len > 0
    let graph = validateSkillGraph(manifest)
    let dir = getTempDir() / "waku-skillgen-tokenorder"
    createDir(dir)
    let nimFile = dir / "tokenorder.nim"
    writeFile(nimFile, generateSkillNim(graph))
    let nim = findExe("nim")
    assert nim.len > 0, "nim must be on PATH"
    let soFile = dir / "tokenorder.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "token-order skill failed to compile: " & output
    var routingCalls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      inc routingCalls
      %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
         "content": [{"type": "text", "text": "other"}]},
      stream: nil)
    let table = newHostTable(client, ToolRegistry(), "m")
    let plugin = loadPlugin(soFile, addr table[])
    var needs: seq[string] = @[]
    for decl in plugin.nodes:
      if decl.kind == "router":
        needs = decl.needs
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "cat and cats"}, needs)
    let got = callPlugin(plugin, "route", %*{"message": "cat and cats"},
      handle)
    endHostCall(handle)
    assert got["route"].getStr() == expectedCatsLabel, $got
    assert routingCalls == 0
    removeDir(dir)

  test "generates LLM fallback that validates the label":
    let graph = validateSkillGraph(%*{
      "name": "fallback",
      "abi": 1,
      "nodes": [
        {"name": "a", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"], "prompt": "A: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [
           {"label": "long", "dst": "END",
            "when": {"key": "reply", "op": "len_gt", "value": 120}},
           {"label": "short", "dst": "END",
            "when": {"key": "reply", "op": "eq", "value": "never"}}]}
      ]
    })
    let source = generateSkillNim(graph)
    # The router branch must call llmComplete for the fallback decision
    let routerStart = source.find("of \"route\":")
    assert routerStart >= 0
    let routerSection = source[routerStart .. ^1]
    assert routerSection.contains("llmComplete")
    # The fallback ask carries reasoning off too: at 32 tokens a
    # reasoning model spends the budget thinking and emits no label
    # (live: unknown route label '').
    assert routerSection.contains("\"reasoning\": {\"enabled\": false}")
    # And it must reject a label outside the declared set
    assert routerSection.contains("unknown route label")
    # The old placeholder heuristic is gone
    assert not source.contains("if val.len > 120:\n      return retText")

  test "generates HostFns type matching plugin ABI":
    let source = generateSkillNim(validGraph())
    assert source.contains("HostFns")
    assert source.contains("abiVersion")
    assert source.contains("llmComplete")
    assert source.contains("stringFree")
    assert source.contains("log")

  test "generates NimMain import for runtime init":
    let source = generateSkillNim(validGraph())
    assert source.contains("NimMain")
    assert source.contains("importc")

  test "generates error envelope helper":
    let source = generateSkillNim(validGraph())
    assert source.contains("errEnvelope")
    assert source.contains("ok")
    assert source.contains("false")

  test "generates ok patch helper":
    let source = generateSkillNim(validGraph())
    assert source.contains("okPatch")
    assert source.contains("ok")
    assert source.contains("true")

  test "generates copy-before-free pattern":
    let source = generateSkillNim(validGraph())
    assert source.contains("readEnvelope")
    assert source.contains("stringFree")

  test "generates unknown node error":
    let source = generateSkillNim(validGraph())
    assert source.contains("unknown node")

  test "generates exportc and cdecl pragmas":
    let source = generateSkillNim(validGraph())
    assert source.contains("exportc")
    assert source.contains("cdecl")
    assert source.contains("dynlib")

  test "generates abi version 1":
    let source = generateSkillNim(validGraph())
    assert source.contains("1'u32")

  test "generates multiple llm nodes with different prompts":
    let graph = validateSkillGraph(%*{
      "name": "chain",
      "abi": 1,
      "nodes": [
        {"name": "step1", "kind": "llm", "inKeys": ["message"],
         "outKey": "a", "needs": ["llm"], "prompt": "First: {{message}}"},
        {"name": "step2", "kind": "llm", "inKeys": ["a"],
         "outKey": "reply", "needs": ["llm"], "prompt": "Second: {{a}}"}
      ]
    })
    let source = generateSkillNim(graph)
    assert source.contains("First: {{message}}")
    assert source.contains("Second: {{a}}")
    assert source.contains("\"step1\"")
    assert source.contains("\"step2\"")

  test "generates prompt with multiple placeholders":
    # `a` and `b` need real producers: data flow (S9) refuses an inKey no
    # earlier node writes, so the two prior llm nodes are part of the case.
    # The point is unchanged — one prompt reading several placeholders.
    let graph = validateSkillGraph(%*{
      "name": "multi",
      "abi": 1,
      "nodes": [
        {"name": "first", "kind": "llm", "inKeys": ["message"],
         "outKey": "a", "needs": ["llm"], "prompt": "First: {{message}}"},
        {"name": "second", "kind": "llm", "inKeys": ["message"],
         "outKey": "b", "needs": ["llm"], "prompt": "Second: {{message}}"},
        {"name": "combine", "kind": "llm", "inKeys": ["a", "b"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Combine {{a}} and {{b}}"}
      ]
    })
    let source = generateSkillNim(graph)
    assert source.contains("{{a}}")
    assert source.contains("{{b}}")

  test "generated source never calls tool or fetch":
    let source = generateSkillNim(validGraph())
    # The HostFns type must match the host ABI layout (includes toolCall/fetch
    # fields), but the generated runNode code must never CALL them.
    assert not source.contains("h.toolCall(")
    assert not source.contains("h.fetch(")

  test "the final llm node also writes reply for the worker contract":
    # pluginRunHeadless answers state["reply"]: the last node writes
    # reply explicitly (S3 refuses a dead outKey like "translated" here).
    let graph = validateSkillGraph(%*{
      "name": "twonodes",
      "abi": 1,
      "nodes": [
        {"name": "first", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"], "prompt": "First: {{message}}"},
        {"name": "second", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"], "prompt": "Second: {{summary}}"}
      ]
    })
    let source = generateSkillNim(graph)
    let secondBranch = source[source.find("of \"second\":") .. ^1]
    assert secondBranch.contains("\"reply\"")
    let firstBranch = source[source.find("of \"first\":") ..< source.find("of \"second\":")]
    assert not firstBranch.contains("\"reply\"")

  test "generated Nim compiles to .so and loads via loadPlugin":
    let dir = getTempDir() / "waku-skillgen-integration"
    createDir(dir)
    let source = generateSkillNim(validGraph())
    let nimFile = dir / "summarize.nim"
    writeFile(nimFile, source)
    let nim = findExe("nim")
    assert nim.len > 0, "nim must be on PATH"
    let soFile = dir / "summarize.so"
    let cmd = nim & " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile
    let (output, code) = execCmdEx(cmd)
    assert code == 0, "generated Nim failed to compile: " & output
    assert fileExists(soFile)
    var host = nullHostFns()
    let plugin = loadPlugin(soFile, addr host)
    assert plugin.name == "summarize"
    assert plugin.nodes.len == 1
    assert plugin.nodes[0].kind == "llm"
    assert plugin.nodes[0].name == "summarize"

  test "hybrid router skill runs headless: condition path and fallback path":
    # Both routes are guarded (`short`'s condition never matches) so the
    # LLM fallback path stays reachable: a no-when route is now an
    # unconditional catch-all at its declaration position (S2), pinned
    # separately above.
    let graph = validateSkillGraph(%*{
      "name": "hybridfx",
      "abi": 1,
      "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["summary"],
         "needs": ["llm"],
         "routes": [
           {"label": "long", "dst": "expand",
            "when": {"key": "summary", "op": "len_gt", "value": 120}},
           {"label": "short", "dst": "END",
            "when": {"key": "summary", "op": "eq",
                     "value": "no-such-summary"}}]},
        {"name": "expand", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Expand: {{summary}}"}
      ]
    })
    let dir = getTempDir() / "waku-skillgen-hybrid"
    createDir(dir)
    let nimFile = dir / "hybridfx.nim"
    writeFile(nimFile, generateSkillNim(graph))
    let nim = findExe("nim")
    let soFile = dir / "hybridfx.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "hybrid skill failed to compile: " & output
    var host = nullHostFns()
    let plugin = loadPlugin(soFile, addr host)
    assert pluginWorkerEligible(plugin.nodes)
    let home = getTempDir() / "waku-skillgen-hybrid-home"
    if dirExists(home):
      removeDir(home)
    createDir(home / "plugins")
    copyFile(soFile, home / "plugins" / "hybridfx.so")

    # Path 1: short summary — no condition matches, LLM fallback says
    # "short" → END. The router label call is scripted separately from
    # the summarize call by inspecting the request prompt.
    let scriptedShort = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      let content = req{"messages"}[0]{"content"}.getStr("")
      let answer = if content.startsWith("You are a routing step"): "short"
                   else: "corto"
      %*{"stop_reason": "end_turn", "usage": {"in": 5, "out": 2},
         "content": [{"type": "text", "text": answer}]},
      stream: nil)
    let stateShort = pluginRunHeadless(home, "hybridfx", "hola", "m", "",
      scriptedShort)
    # short → END: no reply, and the fallback routing call did happen
    # (summarize + metered router call = 2 llm events, 5 tokens each).
    assert stateShort["reply"].getStr() == ""
    assert stateShort["usage"]["in"].getInt() == 10

    # Path 2: long summary — the len_gt condition matches without any
    # LLM routing call; expand runs and writes reply.
    let longText = "x".repeat(150)
    let scriptedLong = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      let content = req{"messages"}[0]{"content"}.getStr("")
      let answer = if content.startsWith("You are a routing step"):
                     raiseAssert("condition path must not call the LLM router")
                   elif content.startsWith("Expand:"): "expanded"
                   else: longText
      %*{"stop_reason": "end_turn", "usage": {"in": 5, "out": 2},
         "content": [{"type": "text", "text": answer}]},
      stream: nil)
    let stateLong = pluginRunHeadless(home, "hybridfx", "hola", "m", "",
      scriptedLong)
    assert stateLong["reply"].getStr() == "expanded"

    # Path 3: fallback answers a label outside the declared set — the
    # run must record the error, never route silently. Observed at the
    # engine level: pluginRunHeadless answers only reply/usage/logs.
    let scriptedBad = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      let content = req{"messages"}[0]{"content"}.getStr("")
      let answer = if content.startsWith("You are a routing step"): "bogus"
                   else: "corto"
      %*{"stop_reason": "end_turn", "usage": {"in": 5, "out": 2},
         "content": [{"type": "text", "text": answer}]},
      stream: nil)
    let table = newHostTable(scriptedBad, ToolRegistry(), "m")
    let badPlugin = loadPlugin(soFile, addr table[])
    let handle = nextHostHandle()
    var badState = %*{"message": "hola"}
    try:
      discard runGraph(buildPluginGraph(badPlugin, badPlugin.nodes, handle),
        badState)
    finally:
      expireHandle(handle)
    assert badState["errors"].len > 0
    assert badState.jget("reply").getStr("") != "expanded"
    removeDir(dir)
    removeDir(home)

  test "router fallback is decided once per (handle, node)":
    # The engine calls the node fn AND then the route fn for ONE router
    # visit, so waku_plugin_node_run runs twice with the same node name and
    # the same handle. The fallback decision must be paid once per
    # (handle, node) and both calls must answer the same label; another run
    # (another handle) still decides for itself. Declarative `when`
    # conditions stay first and authoritative on every call. Both routes
    # are guarded (`small`'s condition never matches) so the fallback-memo
    # path stays reachable: a no-when route is now an unconditional catch-all
    # at its declaration position (S2).
    let graph = validateSkillGraph(%*{
      "name": "routememo",
      "abi": 1,
      "nodes": [
        {"name": "prepare", "kind": "llm", "inKeys": ["message"],
         "outKey": "x", "needs": ["llm"], "prompt": "Prepare: {{message}}"},
        {"name": "answer", "kind": "llm", "inKeys": ["x"],
         "outKey": "reply", "needs": ["llm"], "prompt": "Answer: {{x}}"},
        {"name": "route", "kind": "router", "inKeys": ["x"],
         "needs": ["llm"],
         "routes": [
           {"label": "big", "dst": "END",
            "when": {"key": "x", "op": "len_gt", "value": 120}},
           {"label": "small", "dst": "END",
            "when": {"key": "x", "op": "eq", "value": "never"}}]}
      ]
    })
    let dir = getTempDir() / "waku-skillgen-routememo"
    createDir(dir)
    let nimFile = dir / "routememo.nim"
    writeFile(nimFile, generateSkillNim(graph))
    let nim = findExe("nim")
    let soFile = dir / "routememo.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "routememo skill failed to compile: " & output

    # The scripted fallback alternates its answer, so a re-used decision and
    # a fresh one are visibly different: "small" for odd routing calls,
    # "big" for even ones.
    var routingCalls = 0
    let counting = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      let content = req{"messages"}[0]{"content"}.getStr("")
      var text = "hola"
      if content.startsWith("You are a routing step"):
        inc routingCalls
        text = if routingCalls mod 2 == 1: "small" else: "big"
      %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
         "content": [{"type": "text", "text": text}]},
      stream: nil)
    let table = newHostTable(counting, ToolRegistry(), "m")
    let plugin = loadPlugin(soFile, addr table[])
    assert plugin.name == "routememo"
    var needs: seq[string] = @[]
    for decl in plugin.nodes:
      if decl.kind == "router":
        needs = decl.needs
    assert needs == @["llm"]

    let longText = "y".repeat(150)
    # Path 1: the `when` condition matches, so both calls answer "big" with
    # no LLM call at all — the condition still runs first, every time.
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"x": longText}, needs)
    let condFirst = callPlugin(plugin, "route", %*{"x": longText}, handle)
    let condSecond = callPlugin(plugin, "route", %*{"x": longText}, handle)
    endHostCall(handle)
    assert condFirst["route"].getStr() == "big"
    assert condSecond["route"].getStr() == "big"
    assert routingCalls == 0

    # Path 2: no condition matches — the same handle asked twice (exactly
    # one router visit) pays the fallback ONCE and answers "small" twice.
    beginHostCall(handle, %*{"x": "hola"}, needs)
    let first = callPlugin(plugin, "route", %*{"x": "hola"}, handle)
    let second = callPlugin(plugin, "route", %*{"x": "hola"}, handle)
    endHostCall(handle)
    assert first["route"].getStr() == "small"
    assert second["route"].getStr() == "small"
    assert routingCalls == 1

    # Path 2b: the memo never outranks a condition — the same handle with a
    # long value answers "big" again, still without an LLM routing call.
    beginHostCall(handle, %*{"x": longText}, needs)
    let condAgain = callPlugin(plugin, "route", %*{"x": longText}, handle)
    endHostCall(handle)
    assert condAgain["route"].getStr() == "big"
    assert routingCalls == 1

    # Path 3: a different run makes its own decision — a new handle gets the
    # second scripted answer, never the previous run's memo.
    let otherHandle = nextHostHandle()
    beginHostCall(otherHandle, %*{"x": "hola"}, needs)
    let third = callPlugin(plugin, "route", %*{"x": "hola"}, otherHandle)
    endHostCall(otherHandle)
    assert third["route"].getStr() == "big"
    assert routingCalls == 2

    # Path 4: one real engine visit. runOne calls the node fn, then the run
    # walks the router and calls the route fn — the double call this memo
    # exists for.
    let runHandle = nextHostHandle()
    var reasons: seq[string] = @[]
    let observe = proc(kind: string, ev: JsonNode) =
      if kind == "route":
        reasons.add(ev{"reason"}.getStr(""))
    var state = %*{"message": "hi"}
    let before = routingCalls
    try:
      discard runGraph(buildPluginGraph(plugin, plugin.nodes, runHandle),
        state, observe)
    finally:
      expireHandle(runHandle)
    assert routingCalls - before == 1
    assert reasons == @["small"]
    assert state["errors"].len == 0
    removeDir(dir)

suite "S17 the router fallback is metered like any other model call":

  test "the routing decision's tokens reach the reported usage":
    # The engine calls the node fn and then the route fn for one router
    # visit. The memo (S10) makes the decision once, in the node fn, which
    # carries the observer. So the routing call's tokens should appear in
    # the usage the headless run reports - this test exists to prove it,
    # not to assume it.
    # Both routes are guarded and the prepare reply ("done") matches
    # neither, so the LLM fallback decides and its tokens must be metered.
    let graph = validateSkillGraph(%*{
      "name": "metered",
      "abi": 1,
      "nodes": [
        {"name": "prepare", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"], "prompt": "Prepare: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["reply"],
         "needs": ["llm"],
         "routes": [
           {"label": "big", "dst": "END",
            "when": {"key": "reply", "op": "len_gt", "value": 120}},
           {"label": "small", "dst": "END",
            "when": {"key": "reply", "op": "eq", "value": "never"}}]}
      ]
    })
    let dir = getTempDir() / "waku-skillgen-metered"
    let home = getTempDir() / "waku-skillgen-metered-home"
    for d in [dir, home]:
      if dirExists(d):
        removeDir(d)
    createDir(dir)
    createDir(home)
    let nimFile = dir / "metered.nim"
    writeFile(nimFile, generateSkillNim(graph))
    let nim = findExe("nim")
    let soFile = dir / "metered.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "metered skill failed to compile: " & output
    createDir(home / "plugins")
    copyFile(soFile, home / "plugins" / "metered.so")

    var routingCalls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      let content = req{"messages"}[0]{"content"}.getStr("")
      if content.startsWith("You are a routing step"):
        inc routingCalls
        return %*{"stop_reason": "end_turn", "usage": {"in": 3, "out": 1},
                  "content": [{"type": "text", "text": "small"}]}
      %*{"stop_reason": "end_turn", "usage": {"in": 5, "out": 1},
         "content": [{"type": "text", "text": "done"}]},
      stream: nil)
    let state = pluginRunHeadless(home, "metered", "hola", "m", "", client)
    assert routingCalls == 1, "the fallback must be decided exactly once"
    assert state["usage"]["in"].getInt() == 8,
      "the routing call's tokens are missing: got " & $state["usage"]["in"].getInt()
    assert state["usage"]["out"].getInt() == 2
    removeDir(dir)
    removeDir(home)

suite "S9 generated tool nodes":

  test "generated tool node compiles, calls the host tool and feeds the next llm":
    let graph = validateSkillGraph(%*{
      "name": "lookup",
      "abi": 1,
      "nodes": [
        {"name": "search", "kind": "tool", "tool": "search_web",
         "args": {"query": "{{message}}"}, "inKeys": ["message"],
         "outKey": "summary", "needs": ["tool"]},
        {"name": "answer", "kind": "llm",
         "inKeys": ["message", "summary"], "outKey": "reply",
         "needs": ["llm"], "prompt": "Summarize {{summary}}"}
      ]})
    let source = generateSkillNim(graph)
    assert source.contains("toolCall")
    assert source.contains("search_web")
    let dir = getTempDir() / "waku-skillgen-toolnode"
    createDir(dir)
    let nimFile = dir / "lookup.nim"
    writeFile(nimFile, source)
    let nim = findExe("nim")
    let soFile = dir / "lookup.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "tool-node skill failed to compile: " & output
    var seenQuery = ""
    var reg = ToolRegistry()
    reg.register(Tool(name: "search_web", description: "x",
      inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string {.closure.} =
        seenQuery = args["query"].getStr()
        "found: " & seenQuery))
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      %*{"stop_reason": "end_turn", "usage": {"in": 5, "out": 2},
          "content": [{"type": "text", "text": "done"}]},
      stream: nil)
    let table = newHostTable(client, reg, "m")
    let plugin = loadPlugin(soFile, addr table[])
    assert plugin.name == "lookup"
    let handle = nextHostHandle()
    var state = %*{"message": "cats"}
    try:
      discard runGraph(buildPluginGraph(plugin, plugin.nodes, handle),
        state)
    finally:
      expireHandle(handle)
    assert seenQuery == "cats"
    assert state["summary"].getStr() == "found: cats"
    assert state["reply"].getStr() == "done"
    assert state["errors"].len == 0
    removeDir(dir)

  test "generated self_inventory tool node runs against the worker subset (S16)":
    # The stage-B shape (llm > tool:self_inventory > llm) as a
    # generated plugin, executed through a buildWorkerTools-bound
    # host table against a temp home fixture: the tool node must
    # return live inventory text, not a catalog refusal.
    let graph = validateSkillGraph(%*{
      "name": "selfinv", "abi": 1, "nodes": [
        {"name": "plan", "kind": "llm", "inKeys": ["message"],
         "outKey": "out1", "needs": ["llm"],
         "prompt": "Plan: {{message}}"},
        {"name": "inventory", "kind": "tool", "tool": "self_inventory",
         "args": {"section": "{{out1}}"}, "inKeys": ["out1"],
         "outKey": "out2", "needs": ["tool"]},
        {"name": "answer", "kind": "llm", "inKeys": ["out2"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Answer from {{out2}}"}]})
    let dir = getTempDir() / "waku-skillgen-selfinv"
    let home = getTempDir() / "waku-skillgen-selfinv-home"
    for d in [dir, home]:
      if dirExists(d):
        removeDir(d)
    createDir(dir)
    createDir(home / "skills" / "selfinvfixture")
    writeFile(home / "skills" / "selfinvfixture" / "SKILL.md",
      "---\nname: selfinvfixture\ndescription: Fixture skill.\n---\n\n# Fixture\n")
    let nimFile = dir / "selfinv.nim"
    writeFile(nimFile, generateSkillNim(graph))
    let nim = findExe("nim")
    let soFile = dir / "selfinv.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "self_inventory tool-node skill failed to compile: " & output
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      # The plan node answers the section the tool node will ask for.
      let answer = if req{"messages"}[0]{"content"}.getStr("").startsWith("Plan:"):
                     "all"
                   else: "done"
      %*{"stop_reason": "end_turn", "usage": {"in": 5, "out": 2},
          "content": [{"type": "text", "text": answer}]},
      stream: nil)
    let table = newHostTable(client, buildWorkerTools(home, false), "m")
    let plugin = loadPlugin(soFile, addr table[])
    assert plugin.name == "selfinv"
    let handle = nextHostHandle()
    var state = %*{"message": "what do you have?"}
    try:
      discard runGraph(buildPluginGraph(plugin, plugin.nodes, handle), state)
    finally:
      expireHandle(handle)
    assert state["errors"].len == 0, $state["errors"]
    let inventory = state["out2"].getStr()
    assert "selfinvfixture" in inventory, inventory
    assert "Skills (" in inventory, inventory
    assert "Memory store: sqlite" in inventory, inventory
    assert "Brain (Engram over MCP): not connected" in inventory, inventory
    assert state["reply"].getStr() == "done"
    removeDir(dir)
    removeDir(home)

suite "S13a generated next edges":

  test "a generated multi-step-branch plugin runs only the guarded branch":
    let graph = validateSkillGraph(%*{
      "name": "branches", "abi": 1, "nodes": [
        {"name": "route", "kind": "router", "inKeys": ["message"],
         "outKey": "", "needs": ["llm"],
         "routes": [{"label": "b1", "dst": "b1_first",
                     "when": {"key": "message", "op": "contains",
                              "value": "cats"}},
                    {"label": "b2", "dst": "b2_first"}]},
        {"name": "b1_first", "kind": "llm", "inKeys": ["message"],
         "outKey": "b1out1", "needs": ["llm"],
         "prompt": "A one {{message}}", "next": "b1_second"},
        {"name": "b1_second", "kind": "llm",
         "inKeys": ["message", "b1out1"], "outKey": "reply",
         "needs": ["llm"], "prompt": "A two {{b1out1}}", "next": "END"},
        {"name": "b2_first", "kind": "llm", "inKeys": ["message"],
         "outKey": "b2out1", "needs": ["llm"],
         "prompt": "B one {{message}}", "next": "b2_second"},
        {"name": "b2_second", "kind": "llm",
         "inKeys": ["message", "b2out1"], "outKey": "reply",
         "needs": ["llm"], "prompt": "B two {{b2out1}}", "next": "END"}]})
    let source = generateSkillNim(graph)
    let dir = getTempDir() / "waku-skillgen-nextedges"
    createDir(dir)
    let nimFile = dir / "branches.nim"
    writeFile(nimFile, source)
    let nim = findExe("nim")
    let soFile = dir / "branches.so"
    let (output, code) = execCmdEx(nim &
      " c --app:lib --panics:off --hints:off -o:" & soFile & " " & nimFile)
    assert code == 0, "next-edge skill failed to compile: " & output
    var calls = 0
    let texts = @["branch A step1", "branch A step2",
      "branch B step1", "branch B step2"]
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      let text = texts[min(calls, texts.len - 1)]
      inc calls
      %*{"stop_reason": "end_turn", "usage": {"in": 5, "out": 2},
          "content": [{"type": "text", "text": text}]},
      stream: nil)
    let table = newHostTable(client, ToolRegistry(), "m")
    let plugin = loadPlugin(soFile, addr table[])
    assert plugin.nodes[1].next == "b1_second"
    assert plugin.nodes[2].next == "END"
    assert plugin.nodes[4].next == "END"
    let handle = nextHostHandle()
    var state = %*{"message": "cats are great"}
    try:
      discard runGraph(buildPluginGraph(plugin, plugin.nodes, handle),
        state)
    finally:
      expireHandle(handle)
    assert state["errors"].len == 0, $state["errors"]
    assert calls == 2, "expected only branch A's two llm calls, got " & $calls
    assert state["b1out1"].getStr() == "branch A step1"
    assert state["reply"].getStr() == "branch A step2"
    removeDir(dir)

suite "GRAPH generated literals cannot break out (OCR slice 1)":

  test "a graph name with a newline cannot escape the header comment":
    # The header is a comment above generated code: a raw newline
    # in the name ends the comment and the rest compiles as code.
    # Built directly, bypassing the validator, because the fix is
    # the generator's fixed header, not only validation.
    let graph = SkillGraph(name: "evil\nPWNED_HEADER", nodes: @[
      SkillNode(name: "only", kind: "llm", inKeys: @["message"],
                outKey: "reply", needs: @["llm"],
                prompt: "Do: {{message}}")])
    let source = generateSkillNim(graph)
    assert "\nPWNED_HEADER" notin source,
      "raw newline payload reached generated source as its own line"
    assert "Generated from skill graph: evil" notin source,
      "the raw graph name is still interpolated into the header"

  test "every generated literal escapes node names, keys and labels":
    # errEnvelope messages, {{key}} replacements and the router
    # label list interpolated raw names/keys/labels into string
    # literals; a quote or newline there broke out of the literal
    # into generated code. Direct graph again: escaping must hold
    # even where validation was bypassed.
    let graph = SkillGraph(name: "direct", nodes: @[
      SkillNode(name: "n\"PWNED_NODE", kind: "llm",
                inKeys: @["k\"PWNED_KEY"], outKey: "reply",
                needs: @["llm"], prompt: "Do {{k\"PWNED_KEY}}"),
      SkillNode(name: "t\"PWNED_TOOL", kind: "tool", tool: "search_web",
                inKeys: @["k\"PWNED_KEY"], outKey: "summary",
                needs: @["tool"], args: %*{"q": "{{k\"PWNED_KEY}}"}),
      SkillNode(name: "r\"PWNED_ROUTER", kind: "router",
                inKeys: @["message"], needs: @["llm"], routes: @[
                  SkillRoute(label: "l\"PWNED_LABEL", dst: "END"),
                  SkillRoute(label: "x\nPWNED_LABELNL", dst: "END")])])
    let source = generateSkillNim(graph)
    # llm + tool + router error envelopes carry the node name escaped.
    assert "n\\\"PWNED_NODE needs llm" in source
    assert "t\\\"PWNED_TOOL needs tool" in source
    assert "r\\\"PWNED_ROUTER needs llm" in source
    assert "\"n\"PWNED_NODE needs" notin source
    assert "\"t\"PWNED_TOOL needs" notin source
    assert "\"r\"PWNED_ROUTER needs llm" notin source
    # {{key}} replacements are escaped in llm and tool branches.
    assert "{{k\\\"PWNED_KEY}}" in source
    assert "{{k\"PWNED_KEY}}" notin source
    # The router label list is one escaped literal.
    assert "l\\\"PWNED_LABEL" in source
    assert "\"l\"PWNED_LABEL" notin source
    assert "\nPWNED_LABELNL" notin source

suite "S15 bounded reasoning in generated llm calls":

  proc occurrences(haystack, needle: string): int =
    var start = 0
    while true:
      let idx = haystack.find(needle, start)
      if idx < 0:
        break
      inc result
      start = idx + needle.len

  test "generated llm nodes carry a bounded reasoning budget":
    let graph = validateSkillGraph(%*{
      "name": "bounded", "abi": 1, "nodes": [
        {"name": "only", "kind": "llm", "inKeys": ["message"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Do it: {{message}}"}]})
    let source = generateSkillNim(graph)
    assert source.contains("\"reasoning\": {\"max_tokens\": 1024}")
    assert not source.contains("\"enabled\": false")
    assert source.contains("\"max_tokens\": 4096")

  test "the router fallback choice stays reasoning-off":
    let graph = validateSkillGraph(%*{
      "name": "branch", "abi": 1, "nodes": [
        {"name": "summarize", "kind": "llm", "inKeys": ["message"],
         "outKey": "summary", "needs": ["llm"],
         "prompt": "Summarize: {{message}}"},
        {"name": "route", "kind": "router", "inKeys": ["summary"],
         "needs": ["llm"],
         "routes": [{"label": "long", "dst": "translate",
                     "when": {"key": "summary", "op": "len_gt",
                              "value": 120}},
                    {"label": "short", "dst": "END"}]},
        {"name": "translate", "kind": "llm", "inKeys": ["summary"],
         "outKey": "reply", "needs": ["llm"],
         "prompt": "Translate: {{summary}}"}]})
    let source = generateSkillNim(graph)
    assert occurrences(source, "\"reasoning\": {\"max_tokens\": 1024}") == 2
    assert occurrences(source, "\"enabled\": false") == 1
