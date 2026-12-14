## worker-live-tools T3: hostfns tool/fetch instrumentation.
##
## The seam a plugin `.so` reaches through `HostFns.toolCall`/`fetch`:
## every executed call is timed and reported on the live call's
## observer as a sanitized `tool` event — exactly
## `{tool, duration_ms, ok}`, `ok` derived from the output exactly
## like `sanitizeToolEvent` derives it (an error-shaped output reads
## false). A capability the node never declared is refused before
## execution and emits nothing, like gather's refusals in T2.
##
## Pinned here at the hostfns level with a stub scope registry, so
## no fixture `.so` is needed: the table procs driven are the exact
## ones a plugin calls, and the observer is the exact channel
## `llmComplete` already reports through (`call.notify`).

import std/json
import std/net
import std/os
import std/strutils
import std/unicode
import std/unittest

import ../src/graph/hostfns
import ../src/loop
import ../src/tools

proc stubRegistry(): ToolRegistry =
  result.register(Tool(name: "search_web", description: "stub",
    inputSchema: %*{"type": "object"},
    fn: proc(args: JsonNode): string {.closure.} = "Stub search answer"))
  result.register(Tool(name: "boom_tool", description: "stub",
    inputSchema: %*{"type": "object"},
    fn: proc(args: JsonNode): string {.closure.} = "Error: boom from stub"))
  result.register(Tool(name: "big_tool", description: "stub",
    inputSchema: %*{"type": "object"},
    fn: proc(args: JsonNode): string {.closure.} =
      repeat($Rune(0xE1), 4500) & "SECRET"))

proc deadClient(): LlmClient =
  LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
    raise newException(CatchableError, "no llm here"),
    stream: nil)

proc callTool(table: HostFns, handle: uint64, name, args: string): JsonNode =
  parseJson($table.toolCall(handle, name, args))

proc callFetch(table: HostFns, handle: uint64, req: string): JsonNode =
  parseJson($table.fetch(handle, req))

suite "T3 hostfns tool instrumentation":

  test "an executed tool call notifies one sanitized event":
    var events: seq[JsonNode] = @[]
    var kinds: seq[string] = @[]
    let notify: Observer = proc(kind: string, ev: JsonNode) {.closure.} =
      kinds.add(kind)
      events.add(ev)
    let scope = newHostScope(deadClient(), stubRegistry(), "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "x"}, @["tool", "fetch"], notify)
    let ans = callTool(table, handle, "search_web", """{"query":"nim"}""")
    endHostCall(handle)
    assert ans["ok"].getBool() == true
    assert ans["value"].getStr() == "Stub search answer"
    assert kinds == @["tool"]
    assert events.len == 1
    let ev = events[0]
    # B4 pin moved: the execute result text rides as a capped
    # excerpt; args still never cross.
    assert ev.len == 4
    assert ev["tool"].getStr() == "search_web"
    assert ev["duration_ms"].kind == JInt
    assert ev["duration_ms"].getInt() >= 0
    assert ev["ok"].getBool() == true
    assert ev["output"].getStr() == "Stub search answer"
    assert not ev.hasKey("args")

  test "an error output and an unknown tool both read ok=false":
    var events: seq[JsonNode] = @[]
    let notify: Observer = proc(kind: string, ev: JsonNode) {.closure.} =
      if kind == "tool":
        events.add(ev)
    let scope = newHostScope(deadClient(), stubRegistry(), "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "x"}, @["tool"], notify)
    let boom = callTool(table, handle, "boom_tool", """{}""")
    # The unknown name executes through the scope registry and fails
    # honestly: the error text rides `value` (ok:true envelope, as
    # today) and the event reads ok=false.
    let unknown = callTool(table, handle, "create_event", """{}""")
    endHostCall(handle)
    assert boom["ok"].getBool() == true
    assert boom["value"].getStr() == "Error: boom from stub"
    assert unknown["ok"].getBool() == true
    assert unknown["value"].getStr() == "Error: unknown tool 'create_event'"
    assert events.len == 2
    assert events[0]["tool"].getStr() == "boom_tool"
    assert events[0]["ok"].getBool() == false
    assert events[0]["output"].getStr() == "Error: boom from stub"
    assert events[0]["duration_ms"].kind == JInt
    assert events[1]["tool"].getStr() == "create_event"
    assert events[1]["ok"].getBool() == false
    assert events[1]["output"].getStr() ==
      "Error: unknown tool 'create_event'"
    assert events[1]["duration_ms"].kind == JInt

  test "a huge execute result rides capped at 4000 runes + flag, ok unchanged":
    var events: seq[JsonNode] = @[]
    let notify: Observer = proc(kind: string, ev: JsonNode) {.closure.} =
      if kind == "tool":
        events.add(ev)
    let scope = newHostScope(deadClient(), stubRegistry(), "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "x"}, @["tool"], notify)
    let ans = callTool(table, handle, "big_tool", """{}""")
    endHostCall(handle)
    assert ans["ok"].getBool() == true
    assert events.len == 1
    let ev = events[0]
    assert ev.len == 5
    assert ev["ok"].getBool() == true
    assert ev["output"].getStr().toRunes.len == 4000
    assert ev["output_truncated"].getBool() == true
    assert "SECRET" notin ev["output"].getStr()

  test "a capability the node did not declare is refused, no event":
    var events: seq[JsonNode] = @[]
    let notify: Observer = proc(kind: string, ev: JsonNode) {.closure.} =
      events.add(ev)
    let scope = newHostScope(deadClient(), stubRegistry(), "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "x"}, @["llm"], notify)
    let ans = callTool(table, handle, "search_web", """{}""")
    endHostCall(handle)
    assert ans["ok"].getBool() == false
    assert "did not declare" in ans["error"].getStr()
    assert events.len == 0

  test "a fetch that fails to connect notifies ok=false":
    var events: seq[JsonNode] = @[]
    let notify: Observer = proc(kind: string, ev: JsonNode) {.closure.} =
      if kind == "tool":
        events.add(ev)
    let scope = newHostScope(deadClient(), stubRegistry(), "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "x"}, @["fetch"], notify)
    # Loopback port 1 refuses instantly and offline: the transport
    # failure path is the execution path.
    let ans = callFetch(table, handle,
      """{"url": "http://127.0.0.1:1/", "method": "GET"}""")
    endHostCall(handle)
    assert ans["ok"].getBool() == false
    assert events.len == 1
    let ev = events[0]
    assert ev.len == 3
    assert ev["tool"].getStr() == "fetch"
    assert ev["duration_ms"].kind == JInt
    assert ev["duration_ms"].getInt() >= 0
    assert ev["ok"].getBool() == false
    assert not ev.hasKey("args")
    # No body was ever received, so no output key crosses.
    assert not ev.hasKey("output")

## B4: a fetched body rides as a capped excerpt on the `fetch`
## event (loopback stub server, offline by construction).

type FetchStubCfg = object
  port: int

proc serveFetchStub(cfg: FetchStubCfg) {.thread.} =
  var server = newSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(cfg.port), "127.0.0.1")
  server.listen()
  while true:
    var client: Socket
    accept(server, client)
    try:
      discard client.recvLine()
      while true:
        if client.recvLine().strip().len == 0:
          break
      let body = repeat($Rune(0xE1), 4500) & "SECRET"
      client.send("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n" &
        "Content-Length: " & $body.len &
        "\r\nConnection: close\r\n\r\n" & body)
    except OSError:
      discard
    try:
      client.close()
    except OSError:
      discard

var fetchThread: Thread[FetchStubCfg]
var fetchStubStarted = false

proc freePort(): int =
  var probe = newSocket()
  probe.bindAddr(Port(0), "127.0.0.1")
  let (_, port) = probe.getLocalAddr()
  close(probe)
  int(port)

suite "B4 hostfns fetch excerpt":

  test "a fetched body rides capped at 4000 runes + flag, ok unchanged":
    let port = freePort()
    if not fetchStubStarted:
      fetchStubStarted = true
      createThread(fetchThread, serveFetchStub, FetchStubCfg(port: port))
      for _ in 0 ..< 100:
        try:
          var s = newSocket()
          s.connect("127.0.0.1", Port(port))
          s.close()
          break
        except OSError:
          sleep(50)
    var events: seq[JsonNode] = @[]
    let notify: Observer = proc(kind: string, ev: JsonNode) {.closure.} =
      if kind == "tool":
        events.add(ev)
    let scope = newHostScope(deadClient(), stubRegistry(), "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "x"}, @["fetch"], notify)
    let ans = callFetch(table, handle,
      "{\"url\": \"http://127.0.0.1:" & $port &
      "/big\", \"method\": \"GET\"}")
    endHostCall(handle)
    assert ans["ok"].getBool() == true
    assert ans["value"]["status"].getInt() == 200
    # The plugin still receives the whole body; only the event caps.
    assert "SECRET" in ans["value"]["body"].getStr()
    assert events.len == 1
    let ev = events[0]
    assert ev.len == 5
    assert ev["tool"].getStr() == "fetch"
    assert ev["ok"].getBool() == true
    assert ev["output"].getStr().toRunes.len == 4000
    assert ev["output_truncated"].getBool() == true
    assert "SECRET" notin ev["output"].getStr()
