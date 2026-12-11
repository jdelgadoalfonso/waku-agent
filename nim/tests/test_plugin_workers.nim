## T2 RED: plugin eligibility by manifest needs, and the plugin
## runner child-line shape. Pure and offline: injected fakes only, no
## `.so` loads here — the fixture `.so` pins live with the loader tests.

import std/json
import std/os
import std/osproc
import std/strutils
import std/unittest

import ../src/delegation
import ../src/graph/plugins
import ../src/loop
import ../src/wire
import ../src/worker_plugin
import ../src/workers

proc decl(name, kind: string, needs: seq[string]): PluginNodeDecl =
  PluginNodeDecl(name: name, kind: kind, inKeys: @["message"],
    outKey: name, needs: needs, routes: @[])

suite "T2 plugin eligibility":

  test "pure and llm-only manifests are eligible":
    assert pluginWorkerEligible(@[])  # no nodes, nothing to forbid
    assert pluginWorkerEligible(@[decl("upper", "tool", @[])])
    assert pluginWorkerEligible(@[decl("summarize", "llm", @["llm"])])

  test "tool or fetch needs are eligible since T3 widening":
    # Pin moved (worker-live-tools T3, a user decision in Log L5):
    # eligibility used to refuse tool/fetch needs; it now admits
    # them and the worker's read-only subset registry is the real
    # boundary (plus the per-node `allowed` gate in hostfns).
    assert pluginWorkerEligible(@[decl("search", "tool",
      @["fetch"])])
    assert pluginWorkerEligible(@[decl("upper", "tool", @[]),
      decl("run", "tool", @["tool"])])

  test "a router declaring tool needs is eligible since T3":
    var router = decl("pick", "router", @["tool"])
    router.routes = @[(label: "a", dst: "END")]
    assert pluginWorkerEligible(@[router])

  test "unknown need names enable nothing and stay eligible":
    # `allowed` only gates llm/tool/fetch: a typo enables nothing, so
    # there is nothing a worker could leak through it.
    assert pluginWorkerEligible(@[decl("weird", "tool", @["llms"])])

suite "T2 plugin runner":

  test "a valid task answers event then done with the reply":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "brief digest",
      "draft_path": ""}
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "event"
    assert lines[0]["agent"].getStr() == "plugin:textops"
    assert lines[1]["type"].getStr() == "done"
    assert lines[1]["payload"]["reply"].getStr() == "brief digest"
    assert lines[1]["trace_id"].getStr() == "t_a"
    assert lines[1]["turn_id"].getStr() == "t_b"

  test "usage rides one cost line before done":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "brief digest",
      "draft_path": "",
      "usage": {"kind": "plugin", "model": "m", "in": 7, "out": 3}}
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 3
    assert lines[1]["type"].getStr() == "cost"
    assert lines[1]["payload"]["in"].getInt() == 7
    assert lines[2]["type"].getStr() == "done"

  test "no usage means no invented charge":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "brief digest",
      "draft_path": ""}
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 2

  test "an invalid task answers one error line":
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "unreachable"}
    let lines = runPluginWorker("plugin:textops", %*{"v": 9}, fake)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"

  test "a failing run answers error, never raises":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode =
      raise newException(CatchableError, "plugin boom")
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"

  test "a failing run with partial usage still books cost":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    var err = newException(PluginFailed, "plugin boom")
    err.usage = %*{"kind": "plugin", "model": "m", "in": 4, "out": 2}
    let boom: PluginFn = proc(): JsonNode =
      raise err
    let lines = runPluginWorker("plugin:textops", task, boom)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "cost"
    assert lines[0]["payload"]["in"].getInt() == 4
    assert lines[1]["type"].getStr() == "error"

  test "a bare PluginFailed without usage still answers one error line":
    # The usage field is nil unless the raiser assigns it; dereferencing
    # it must not escape the documented never-raises contract.
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode =
      raise newException(PluginFailed, "bare boom")
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"

  test "an empty reply with usage still books cost":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "",
      "draft_path": "",
      "usage": {"kind": "plugin", "model": "m", "in": 5, "out": 1}}
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "cost"
    assert lines[1]["type"].getStr() == "error"

  test "logged lines ride message lines before done":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "brief digest",
      "draft_path": "",
      "logs": [{"level": "info", "message": "thinking out loud"}]}
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 3
    assert lines[0]["type"].getStr() == "event"
    assert lines[1]["type"].getStr() == "message"
    assert lines[1]["payload"]["kind"].getStr() == "log"
    assert lines[1]["payload"]["text"].getStr() == "thinking out loud"
    assert lines[2]["type"].getStr() == "done"

  test "a plugin that answers nothing fails open with one error line":
    # An empty reply would read as success — say so instead, and the
    # parent fails open on the missing claim like any error line.
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "",
      "draft_path": ""}
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert "answered nothing" in lines[0]["payload"]["message"].getStr()

  test "T3: state steps and tool events ride sanitized before done":
    # The engine's node_end carries `keys` and `workflow`, and a tool
    # event carries args/output: the allowlist is {node, ms, error} for
    # steps and {tool, duration_ms, ok} for tools, nothing else crosses.
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "brief digest",
      "draft_path": "",
      "steps": [{"node": "summarize", "ms": 9, "error": newJNull(),
                 "keys": ["reply"], "workflow": "textops",
                 "args": {"secret": 1}, "output": "SECRET"}],
      "tool_events": [{"tool": "echo", "duration_ms": 1, "ok": true,
                       "args": {}, "output": "hi"}],
      "usage": {"kind": "plugin", "model": "m", "in": 7, "out": 3}}
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 5
    assert lines[0]["type"].getStr() == "event"
    let step = lines[1]["payload"]
    assert lines[1]["agent"].getStr() == "plugin:textops"
    assert step.len == 4
    assert step["kind"].getStr() == "node_end"
    assert step["node"].getStr() == "summarize"
    assert step["ms"].getInt() == 9
    assert step["error"].kind == JNull
    assert not step.hasKey("keys")
    assert not step.hasKey("workflow")
    assert not step.hasKey("args")
    assert not step.hasKey("output")
    let tool = lines[2]["payload"]
    # B4 pin moved: the string output rides as a capped excerpt;
    # args still never cross.
    assert tool.len == 5
    assert tool["kind"].getStr() == "tool"
    assert tool["tool"].getStr() == "echo"
    assert tool["output"].getStr() == "hi"
    assert not tool.hasKey("args")
    assert lines[3]["type"].getStr() == "cost"
    assert lines[4]["type"].getStr() == "done"

  test "T3: a failed run emits its steps and tools before cost and error":
    # Choice, pinned: partial internals ride ahead of the error line so
    # a crashed run still shows where it spent its time and tokens.
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    var err = newException(PluginFailed, "plugin boom")
    err.usage = %*{"kind": "plugin", "model": "m", "in": 4, "out": 2}
    err.steps = parseJson("""[{"node": "summarize", "ms": 9,
      "error": "boom", "keys": ["reply"], "output": "SECRET"}]""")
    err.toolEvents = parseJson("""[{"tool": "echo", "duration_ms": 2,
      "ok": false, "args": {"secret": 1}}]""")
    let boom: PluginFn = proc(): JsonNode = raise err
    let lines = runPluginWorker("plugin:textops", task, boom)
    assert lines.len == 4
    assert lines[0]["type"].getStr() == "event"
    assert lines[0]["payload"]["kind"].getStr() == "node_end"
    assert lines[0]["payload"]["error"].getStr() == "boom"
    assert not lines[0]["payload"].hasKey("keys")
    assert not lines[0]["payload"].hasKey("output")
    assert lines[1]["payload"]["kind"].getStr() == "tool"
    assert not lines[1]["payload"].hasKey("args")
    assert lines[2]["type"].getStr() == "cost"
    assert lines[2]["payload"]["in"].getInt() == 4
    assert lines[3]["type"].getStr() == "error"

  test "T3: a failed run with steps but no usage emits steps then error":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    var err = newException(PluginFailed, "bare boom")
    err.steps = parseJson("""[{"node": "summarize", "ms": 9,
      "error": null}]""")
    let boom: PluginFn = proc(): JsonNode = raise err
    let lines = runPluginWorker("plugin:textops", task, boom)
    assert lines.len == 2
    assert lines[0]["payload"]["kind"].getStr() == "node_end"
    assert lines[1]["type"].getStr() == "error"

  test "T3: an empty reply emits its steps before cost and error":
    let task = makeTaskLine("t_a", "t_b", "summarize this", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "",
      "draft_path": "",
      "steps": [{"node": "summarize", "ms": 9, "error": "empty"}],
      "usage": {"kind": "plugin", "model": "m", "in": 5, "out": 1}}
    let lines = runPluginWorker("plugin:textops", task, fake)
    assert lines.len == 3
    assert lines[0]["payload"]["kind"].getStr() == "node_end"
    assert lines[1]["type"].getStr() == "cost"
    assert lines[2]["type"].getStr() == "error"

proc buildFixture(dir, name, source: string): string =
  let nim = findExe("nim")
  assert nim.len > 0, "nim must be on PATH to build the fixture"
  if dirExists(dir):
    removeDir(dir)
  createDir(dir)
  let target = dir / name
  let cmd = nim & " c --app:lib --panics:off --hints:off" &
    " -o:" & target & " tests/" & source
  let (output, code) = execCmdEx(cmd)
  assert code == 0, "fixture build failed: " & output
  return target

proc deadClient(): LlmClient =
  LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
    raise newException(CatchableError, "no llm here"),
    stream: nil)

suite "T2 headless plugin run":

  test "an eligible fixture runs headless with no cost line":
    let dir = getTempDir() / "waku-pw-fixture"
    discard buildFixture(dir, "workergreet.so", "fixture_plugin_worker.nim")
    let home = getTempDir() / "waku-pw-home"
    if dirExists(home):
      removeDir(home)
    createDir(home / "plugins")
    copyFile(dir / "workergreet.so", home / "plugins" / "workergreet.so")
    let task = makeTaskLine("t_a", "t_b", "echo hi", "", 1000, 1)
    let state = pluginRunHeadless(home, "workergreet", "echo hi", "m",
      "", deadClient())
    assert state["reply"].getStr() == "hello: echo hi"
    assert state.jget("usage").kind != JObject  # no llm, no charge
    # T3: the engine's node_end landed in the state sanitized — the
    # allowlist {node, ms, error}, so the engine's `keys`/`workflow`
    # and any state blob never reach a child line.
    assert state["steps"].kind == JArray
    assert state["steps"].len == 1
    let step = state["steps"][0]
    assert step.len == 3
    assert step["node"].getStr() == "plugin:workergreet/greet"
    assert step["error"].kind == JNull
    assert not step.hasKey("keys")
    assert not step.hasKey("workflow")
    let lines = runPluginWorker("plugin:workergreet", task,
      proc(): JsonNode = state)
    assert lines.len == 3
    assert lines[1]["type"].getStr() == "event"
    assert lines[1]["payload"]["kind"].getStr() == "node_end"
    assert lines[1]["payload"]["node"].getStr() ==
      "plugin:workergreet/greet"
    assert lines[^1]["type"].getStr() == "done"
    assert lines[^1]["payload"]["reply"].getStr() == "hello: echo hi"
    removeDir(dir)
    removeDir(home)

  test "a tool-needing manifest now runs headless (T3 widening)":
    # Pin moved (worker-live-tools T3): this fixture was refused at
    # the eligibility gate before running anything. Tool/fetch
    # needs are eligible now, so the manifest runs; the fixture's
    # node answers ok:false by construction, which surfaces as a
    # sanitized node_end step error ahead of the empty-reply error.
    let dir = getTempDir() / "waku-pw-toolneeds"
    discard buildFixture(dir, "toolhungry.so", "fixture_plugin_toolneeds.nim")
    let home = getTempDir() / "waku-pw-toolhome"
    if dirExists(home):
      removeDir(home)
    createDir(home / "plugins")
    copyFile(dir / "toolhungry.so", home / "plugins" / "toolhungry.so")
    let task = makeTaskLine("t_a", "t_b", "fetch this", "", 1000, 1)
    let lines = runPluginWorker("plugin:toolhungry", task,
      proc(): JsonNode =
        pluginRunHeadless(home, "toolhungry", "fetch this", "m", "",
          deadClient()))
    assert lines.len == 2
    assert lines[0]["type"].getStr() == "event"
    assert lines[0]["payload"]["kind"].getStr() == "node_end"
    assert lines[0]["payload"]["node"].getStr() ==
      "plugin:toolhungry/fetchit"
    # errorText prefixes the exception type; the fixture's own
    # refusal sentence rides inside it.
    assert "must never run" in lines[0]["payload"]["error"].getStr()
    assert lines[1]["type"].getStr() == "error"
    assert "answered nothing" in lines[1]["payload"]["message"].getStr()
    removeDir(dir)
    removeDir(home)

  test "a missing plugin file fails open with one error line":
    let home = getTempDir() / "waku-pw-missing"
    if dirExists(home):
      removeDir(home)
    createDir(home / "plugins")
    let task = makeTaskLine("t_a", "t_b", "echo hi", "", 1000, 1)
    let lines = runPluginWorker("plugin:ghost", task,
      proc(): JsonNode =
        pluginRunHeadless(home, "ghost", "echo hi", "m", "",
          deadClient()))
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    removeDir(home)

suite "T2 wire handoff":
  test "the runner closure reads the wire task field":
    # Regression pin: runWorkerCmd used to read task["message"] while
    # the wire carries "task", so every production plugin delegation
    # ran on an empty message. The closure must read the wire field.
    let dir = getTempDir() / "waku-pw-handoff"
    discard buildFixture(dir, "workergreet.so", "fixture_plugin_worker.nim")
    let home = getTempDir() / "waku-pw-handoff-home"
    if dirExists(home):
      removeDir(home)
    createDir(home / "plugins")
    copyFile(dir / "workergreet.so", home / "plugins" / "workergreet.so")
    let line = $makeTaskLine("t_a", "t_b", "echo hi", "", 1000, 1)
    let run = pluginTaskRunner(home, "workergreet", line, "m", "",
      deadClient())
    let task = parseJson(line.strip())
    let lines = runPluginWorker("plugin:workergreet", task, run)
    assert lines[^1]["type"].getStr() == "done"
    assert lines[^1]["payload"]["reply"].getStr() == "hello: echo hi"
    removeDir(dir)
    removeDir(home)

suite "T2 plugin gate and dispatch":

  test "a plugin table entry answers through the lookup":
    let task = makeTaskLine("t_a", "t_b", "echo hi", "", 1000, 1)
    let fake: PluginFn = proc(): JsonNode = %*{"reply": "hi",
      "draft_path": ""}
    let table = @[(agent: "plugin:workergreet",
      body: pluginBody("plugin:workergreet", fake))]
    let lines = runWorkerLines("plugin:workergreet", $task, table)
    assert lines.len == 2
    assert lines[1]["type"].getStr() == "done"
    assert lines[1]["payload"]["reply"].getStr() == "hi"

  test "no loaded plugin means no plugin worker names":
    assert pluginWorkerNames(@[]) == @[]
    assert pluginWorkerNames(@["plugin:ghost"]) == @[]
    assert pluginWorkerNames(@["gather"]) == @[]

  test "a loaded eligible plugin names its worker":
    var host = nullHostFns()
    let dir = getTempDir() / "waku-pw-gate"
    discard buildFixture(dir, "workergreet.so", "fixture_plugin_worker.nim")
    let plugin = loadPlugin(dir / "workergreet.so", addr host)
    assert plugin.name == "workergreet"
    registerLoadedPlugin(plugin)
    assert pluginWorkerNames(@["plugin:workergreet",
                               "plugin:ghost"]) == @["plugin:workergreet"]
    assert pluginWorkerNames(@["gather",
                               "plugin:workergreet"]) == @["plugin:workergreet"]
    removeDir(dir)

suite "T4 textops-shaped worker proof":

  test "textops shape (pure+llm+router) is eligible and runs headless":
    let dir = getTempDir() / "waku-pw-textops"
    discard buildFixture(dir, "textopsfx.so", "fixture_plugin_textops.nim")
    var host = nullHostFns()
    let plugin = loadPlugin(dir / "textopsfx.so", addr host)
    assert pluginWorkerEligible(plugin.nodes)
    let scripted = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      %*{"stop_reason": "end_turn", "usage": {"in": 7, "out": 3},
         "content": [{"type": "text", "text": "corto"}]},
      stream: nil)
    let home = getTempDir() / "waku-pw-textops-home"
    if dirExists(home):
      removeDir(home)
    createDir(home / "plugins")
    copyFile(dir / "textopsfx.so", home / "plugins" / "textopsfx.so")
    let state = pluginRunHeadless(home, "textopsfx", "hola mundo", "m",
      "", scripted)
    assert state["reply"].getStr() == "corto"
    assert state["usage"]["in"].getInt() == 7
    let longText = "esta es una frase deliberadamente larga para superar los ciento veinte caracteres y forzar la rama long del router hacia expand sin duda alguna"
    assert longText.len > 120
    let scriptedLong = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      %*{"stop_reason": "end_turn", "usage": {"in": 7, "out": 3},
         "content": [{"type": "text", "text": longText}]},
      stream: nil)
    let stateLong = pluginRunHeadless(home, "textopsfx", "hola mundo", "m",
      "", scriptedLong)
    assert stateLong["reply"].getStr() == longText & " [...]"
    removeDir(dir)
    removeDir(home)

  test "summarize retries with more headroom when the model answers thinking-only":
    # Live bug 2026-12-10: a reasoning model spent the node's whole
    # max_tokens thinking and returned no text block, so summarize
    # errored, the router never ran, and the worker answered
    # "plugin answered nothing" despite a paid-for LLM call. The
    # node must retry once with a bigger cap instead of giving up.
    let dir = getTempDir() / "waku-pw-textops-retry"
    discard buildFixture(dir, "textopsfx.so", "fixture_plugin_textops.nim")
    var host = nullHostFns()
    discard loadPlugin(dir / "textopsfx.so", addr host)
    let scripted = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      if req["max_tokens"].getInt(0) <= 64:
        %*{"stop_reason": "max_tokens", "usage": {"in": 7, "out": 64},
           "content": [{"type": "thinking", "thinking": "todavia pensando"}]}
      else:
        %*{"stop_reason": "max_tokens", "usage": {"in": 7, "out": 3},
           "content": [{"type": "text", "text": "corto"}]},
      stream: nil)
    let home = getTempDir() / "waku-pw-textops-retry-home"
    if dirExists(home):
      removeDir(home)
    createDir(home / "plugins")
    copyFile(dir / "textopsfx.so", home / "plugins" / "textopsfx.so")
    let state = pluginRunHeadless(home, "textopsfx", "hola mundo", "m",
      "", scripted)
    assert state["reply"].getStr() == "corto"
    assert state["usage"]["in"].getInt() == 14
    removeDir(dir)
    removeDir(home)
