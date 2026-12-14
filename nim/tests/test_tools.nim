## Phase 2a tests: the tool registry contract. Pure and offline.

import std/json
import std/os
import std/strutils
import std/times
import std/unittest

import ../src/tools

proc echoTool(): Tool =
  Tool(name: "echo", description: "repeat the text",
       inputSchema: %*{"type": "object",
                       "properties": {"text": {"type": "string"}},
                       "required": ["text"]},
       fn: proc(args: JsonNode): string = args["text"].getStr())

suite "phase 2a registry":
  test "schemas returns the Messages API shape in order":
    var reg: ToolRegistry
    reg.register(echoTool())
    reg.register(Tool(name: "second", description: "s", inputSchema: %*{},
                      fn: proc(args: JsonNode): string = ""))
    let s = reg.schemas()
    assert s.len == 2
    assert s[0]["name"].getStr() == "echo"
    assert s[0]["input_schema"]["required"][0].getStr() == "text"
    assert s[1]["name"].getStr() == "second"
    assert "fn" notin s[0]

  test "execute runs the tool and observes its string":
    var reg: ToolRegistry
    reg.register(echoTool())
    assert reg.execute("echo", %*{"text": "hi"}) == "hi"

  test "execute reports an unknown tool instead of crashing":
    var reg: ToolRegistry
    assert reg.execute("nope", %*{}) == "Error: unknown tool 'nope'"
    assert not reg.hasTool("nope")
    reg.register(echoTool())
    assert reg.hasTool("echo")

  test "execute surfaces a raising tool as text":
    var reg: ToolRegistry
    reg.register(Tool(name: "boom", description: "b", inputSchema: %*{},
                      fn: proc(args: JsonNode): string = raise newException(ValueError, "kaput")))
    assert reg.execute("boom", %*{}) == "Error running boom: kaput"

  test "re-registering a name replaces the tool":
    var reg: ToolRegistry
    reg.register(echoTool())
    reg.register(Tool(name: "echo", description: "v2", inputSchema: %*{},
                      fn: proc(args: JsonNode): string = "v2"))
    assert reg.execute("echo", %*{"text": "hi"}) == "v2"
    assert reg.schemas().len == 1

proc writeExecPipe(path, body: string) =
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

suite "runProcess live subprocess (PIPE)":
  test "a child flooding stdout and stderr completes with its exit code":
    # Both streams flood past the ~64 KB pipe buffer concurrently. A
    # runner that only reads after exit (or reads one stream fully
    # before the other) deadlocks: the child blocks on write, never
    # exits, and is killed at the deadline instead of answering 3.
    let dir = getTempDir() / "waku-runprocess-flood"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let scriptPath = dir / "flood"
    writeExecPipe(scriptPath, """#!/bin/sh
head -c 1000000 /dev/zero >&2 &
head -c 1000000 /dev/zero
wait
exit 3
""")
    let started = epochTime()
    let res = runProcess(@[scriptPath], timeoutSec = 20)
    let elapsed = epochTime() - started
    assert not res.timedOut, "flooded child was killed, not drained"
    assert res.code == 3
    assert res.stdout.len == 1_000_000
    assert res.stderr.len == 1_000_000
    assert elapsed < 20.0, "flood took " & $elapsed & "s"
    removeDir(dir)

  test "a child that never exits is killed at the deadline, output kept":
    let dir = getTempDir() / "waku-runprocess-timeout"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let scriptPath = dir / "hang"
    writeExecPipe(scriptPath, "#!/bin/sh\nprintf 'ready\\n'\nsleep 30\n")
    let started = epochTime()
    let res = runProcess(@[scriptPath], timeoutSec = 1)
    let elapsed = epochTime() - started
    assert res.timedOut
    assert res.code == 124
    assert "ready" in res.stdout
    assert elapsed < 10.0, "deadline kill took " & $elapsed & "s"
    removeDir(dir)
