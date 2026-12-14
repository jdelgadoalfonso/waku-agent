## OCR slice 5 (T8): JSONSHAPE + FAILOPEN clusters.
##
## JSONSHAPE: provider JSON reaches `wire.jget` and friends possibly nil,
## missing-keyed or wrong-kind; the contract pinned here is the one callers
## already handle ("not present" reads as JNull/""/0, never a crash).
## FAILOPEN: seams whose documents promise never-raise (tool execute,
## runChecks, brain readReport, gateway supervisor, hostfns C boundary,
## app receipt, gather safeScan, worker_brief) must also absorb a Defect
## from the seam below them and answer their existing failure value.
## Offline only: scripted fakes, temp homes, no network.

import std/json
import std/os
import std/strutils
import std/tables
import std/unittest

import db_connector/db_sqlite

import ../src/app
import ../src/brain
import ../src/db
import ../src/delegation
import ../src/episodes
import ../src/factstore
import ../src/gather
import ../src/gateway
import ../src/gmail
import ../src/graph/hostfns
import ../src/judgment_cases
import ../src/langmem
import ../src/loop
import ../src/pgvector
import ../src/memory
import ../src/memory_live
import ../src/tools
import ../src/trim
import ../src/turn_evals
import ../src/wire
import ../src/worker_brief

proc defectIndex(): int =
  ## A real IndexDefect from a runtime index, the shape a bounds bug in a
  ## seam below would throw. (Not `newException(Defect, ...)`: the point
  ## is the mechanism, not the type name.)
  let idx = 5
  @[1, 2][idx]

type
  Answer = proc(url: string): tuple[status: int, text: string] {.closure.}

proc freshHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc tokenFile(home: string) =
  let record = %*{"token": "access-1", "refresh_token": "r",
    "client_id": "cid", "client_secret": "s",
    "scopes": ["https://www.googleapis.com/auth/gmail.readonly"],
    "expiry": 1_700_000_000}
  writeFile(home / "gmail-token.json", $record)

suite "JSONSHAPE wire seam":
  test "jget is nil-safe: nil node reads as not present":
    var noNode: JsonNode
    assert jget(noNode, "x").kind == JNull
    assert jget(%5, "x").kind == JNull
    assert jget(newJNull(), "x").kind == JNull
    assert jget(%*{"x": 1}, "y").kind == JNull
    assert jget(%*{"x": 1}, "x").getInt() == 1

  test "extraTruthy and textOf tolerate nil and wrong kinds":
    var noNode: JsonNode
    assert not extraTruthy(noNode)
    assert textOf(noNode) == ""
    assert textOf(newJNull()) == ""
    assert textOf(%*{"type": "text", "text": "hi"}) == ""

  test "withMaxTokensKey tolerates nil and non-objects":
    var noNode: JsonNode
    assert withMaxTokensKey(noNode).isNil
    assert withMaxTokensKey(%5) == %5

  test "toOpenAi tolerates malformed messages":
    var noNode: JsonNode
    assert toOpenAi("m", noNode, 10)["messages"].len == 0
    let req = toOpenAi("m", %*[
      {"role": "user"},
      "not a message",
      {"role": "assistant", "content": [
        {"type": "tool_use", "input": {}}]},
      {"role": "user", "content": [
        {"type": "tool_result", "content": [
          {"type": "text", "text": "a"},
          {"type": "text", "text": "b"}]}]}], 10)
    assert req["messages"].len == 2
    assert req["messages"][0]["tool_calls"][0]["id"].getStr() == ""
    assert req["messages"][0]["tool_calls"][0]["function"]["name"].getStr() == ""
    # tool_result array content flattens instead of dropping to ""
    assert req["messages"][1]["content"].getStr() == "ab"
    assert req["messages"][1]["tool_call_id"].getStr() == ""

  test "toOpenAi tools tolerate missing fields":
    let req = toOpenAi("m", %*[{"role": "user", "content": "hi"}], 10,
      tools = %*[{"name": "ping"}])
    assert req["tools"][0]["function"]["name"].getStr() == "ping"
    assert req["tools"][0]["function"]["description"].getStr() == ""
    assert req["tools"][0]["function"]["parameters"].kind == JNull

  test "fromOpenAi tolerates shapeless choices and calls":
    var noNode: JsonNode
    try:
      discard fromOpenAi("m", noNode)
      assert false, "must raise"
    except CatchableError as e:
      assert "endpoint returned no choices" in e.msg
    let bare = fromOpenAi("m", %*{"choices": [5]})
    assert bare["content"] == newJArray()
    let noFn = fromOpenAi("m", %*{
      "choices": [{"message": {"content": nil, "tool_calls": [
        {"id": "t1"},
        {"id": "t2", "function": {"name": "ping", "arguments": "[1,2]"}}]}}]})
    assert noFn["content"][0]["input"] == %*{}
    assert noFn["content"][0]["name"].getStr() == ""
    # non-object arguments coerce to {}: every consumer reads args as an object
    assert noFn["content"][1]["input"] == %*{}

suite "JSONSHAPE loop responses":
  proc echoRegistry(): ToolRegistry =
    result.register(Tool(name: "echo", description: "e",
      inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string = "ok"))

  test "a response without usage or stop_reason still answers":
    let client = LlmClient(create: proc(req: JsonNode): JsonNode =
      %*{"content": [{"type": "text", "text": "hi"}]})
    var messages = @[%*{"role": "user", "content": "hi"}]
    var llmEvents: seq[JsonNode] = @[]
    let res = runLoop(client, "m", "sys", messages, echoRegistry(), 10,
      2048, proc(kind: string, ev: JsonNode) {.closure.} =
        if kind == "llm": llmEvents.add(ev))
    assert res.reply == "hi"
    assert llmEvents[0]["stop_reason"].getStr() == ""
    assert llmEvents[0]["usage"]["in"].getInt() == 0

  test "a response without content answers empty instead of raising":
    let client = LlmClient(create: proc(req: JsonNode): JsonNode =
      %*{"stop_reason": "end_turn"})
    var messages = @[%*{"role": "user", "content": "hi"}]
    let res = runLoop(client, "m", "sys", messages, echoRegistry())
    assert res.reply == ""

  test "a streaming Defect falls back to one plain call, like a hiccup":
    let client = LlmClient(
      create: proc(req: JsonNode): JsonNode {.closure.} =
        %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
            "content": [{"type": "text", "text": "recovered"}]},
      stream: proc(req: JsonNode, onText: TextFn): JsonNode {.closure.} =
        discard defectIndex()
        newJObject())
    var messages = @[%*{"role": "user", "content": "hi"}]
    let res = runLoop(client, "m", "sys", messages, echoRegistry(), 10,
      2048, nil, true)
    assert res.reply == "recovered"

  test "finalAnswer tolerates a shapeless response":
    let client = LlmClient(create: proc(req: JsonNode): JsonNode =
      %*{"content": [{"type": "text", "text": "final"}]})
    var messages = @[%*{"role": "user", "content": "hi"}]
    let noTrim: Trim = nil
    let obs: Observer = proc(kind: string, ev: JsonNode) {.closure.} = discard
    assert finalAnswer(client, "m", "sys", messages, echoRegistry(), 100,
      obs, noTrim, 3) == "final"

suite "JSONSHAPE brain rows (brain:275 reproduction)":
  test "a well-formed row parses as before":
    let found = brainEntries("[3] #7 (discovery) — Title\nbody line")
    assert found.len == 1
    assert found[0]["id"].getStr() == "#7"
    assert found[0]["title"].getStr() == "Title"
    assert found[0]["kind"].getStr() == "discovery"

  test "a row line without a closing bracket is not a header":
    let found = brainEntries("[abc #7 — Title\nbody line")
    assert found.len == 0

  test "a row ending at the dash keeps its id and body":
    let found = brainEntries("[3] #7 —\nbody line")
    assert found.len == 1
    assert found[0]["id"].getStr() == "#7"
    assert found[0]["title"].getStr() == ""
    assert "body line" in found[0]["text"].getStr()

  test "a row without a dash keeps its id and body":
    let found = brainEntries("[3] #7\nbody line")
    assert found.len == 1
    assert found[0]["id"].getStr() == "#7"
    assert "body line" in found[0]["text"].getStr()

suite "JSONSHAPE gmail":
  test "a malformed metadata body reads as empty headers, not a crash":
    let home = freshHome("waku-jsonshape-gmail")
    tokenFile(home)
    let fetch: GmailHttpFn = proc(url, meth, body, bearer: string):
        tuple[status: int, text: string] {.closure.} =
      if "/messages/m1?" in url: (200, "this is not json")
      else: (200, """{"messages": [{"id": "m1"}]}""")
    let text = gmailSearch(fetch, home, 1_699_000_000, "", 10)
    assert text == "m1 |  |  | "
    removeDir(home)

suite "JSONSHAPE memory_live":
  proc textClient(answer: JsonNode): LlmClient =
    LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} = answer)

  test "a nil gate answer fails open with the raw message":
    var noNode: JsonNode
    let (retrieve, query, _) = shouldRetrieve(textClient(noNode), "mini",
      "when do we meet?")
    assert retrieve
    assert query == "when do we meet?"

  test "a summarizer answer with the brace pair flipped keeps rows pending":
    let home = freshHome("waku-jsonshape-consolidate")
    let db = connectDb(home)
    let facts = sqliteFactStore(db)
    let episodes = sqliteEpisodeStore(db)
    logChat(db, "hi", "hello")
    logChat(db, "again", "noted")
    let client = textClient(%*{"content": [
      {"type": "text", "text": "} { not json"}]})
    assert consolidateIfDue(db, facts, episodes, client, "mini", 1) == 0
    for row in db.getAllRows(sql"SELECT consolidated FROM chat_log"):
      assert row[0] == "0"
    db.close()
    removeDir(home)

suite "JSONSHAPE judgment cases":
  test "suiteList tolerates nil and non-object registries":
    var noNode: JsonNode
    assert suiteList(noNode) == newJArray()
    assert suiteList(%5) == newJArray()
    assert suiteList(%*{"s": 5}) == newJArray()

  test "isRight tolerates nil expected and answer":
    var noNode: JsonNode
    assert isRight("noul", noNode, noNode)
    assert not isRight("choice", %"a", noNode)
    assert not isRight("score", noNode, noNode)

suite "JSONSHAPE brain context":
  test "brainContext tolerates entries with missing fields":
    let ctx = brainContext(@[%*{"id": "#1"}])
    assert "#1" in ctx
    assert "date unknown" in ctx

suite "FAILOPEN tools":
  test "a tool raising a Defect answers as error text, like any failure":
    var reg: ToolRegistry
    reg.register(Tool(name: "defecttool", description: "d",
      inputSchema: %*{}, fn: proc(args: JsonNode): string {.closure.} =
        discard defectIndex()
        "never"))
    let outp = reg.execute("defecttool", %*{})
    assert outp.startsWith("Error running defecttool:")

  test "strArg and intArg tolerate nil args":
    var noNode: JsonNode
    assert strArg(noNode, "k", "dflt") == "dflt"
    assert intArg(noNode, "k", 7) == 7

suite "FAILOPEN turn_evals runChecks":
  test "a check raising a Defect is n/a, like a CatchableError":
    proc broken(v: JsonNode): JsonNode =
      discard defectIndex()
      newJNull()
    let turn = %*{"turn_id": "t_abc123",
      "ts": "2026-10-05T10:00:00+00:00", "user_message": "hi",
      "reply": "Forty-two.", "events": []}
    let scores = runChecks(turn, usd = %0.1,
      checks = @[("spend_claim", CheckFn(broken))])
    assert scores.len == 1
    assert scores[0]["value"].kind == JNull
    assert scores[0]["note"].getStr() == "check error"

suite "FAILOPEN brain readReport":
  test "a get raising a Defect keeps the snippet":
    let backend = BrainBackend(
      get: proc(args: JsonNode): string {.closure.} =
        discard defectIndex()
        "",
      digest: proc(body: string): string {.closure.} = body)
    let (body, digest) = readReport(backend, "#12")
    assert body == "" and digest == ""

  test "a digest raising a Defect keeps the body, drops the digest":
    let backend = BrainBackend(
      get: proc(args: JsonNode): string {.closure.} =
        $ %*{"result": reportMarkerOf & "\n# T\nbody"},
      digest: proc(body: string): string {.closure.} =
        discard defectIndex()
        "")
    let (body, digest) = readReport(backend, "#12")
    assert reportMarkerOf in body
    assert digest == ""
    assert reportDigest(backend, "#12") == ""

  test "a search raising a Defect is skipped, never fatal":
    let backend = BrainBackend(
      search: proc(args: JsonNode): string {.closure.} =
        discard defectIndex()
        "")
    let (_, used, context, _) = readFirst("research mem0", backend)
    assert used.len == 0
    assert context == ""

suite "FAILOPEN gateway supervisor":
  proc statusOk(key: string): GatewayReport {.closure.} =
    GatewayReport(ok: true, message: "connected")

  test "a starter raising a Defect becomes an error report":
    var sup = newSupervisor({"tg": StarterFn(
      proc(): bool {.closure.} =
        discard defectIndex()
        true)},
      {"tg": @["TELEGRAM_BOT_TOKEN"]},
      StopFn(proc(key: string) {.closure.} = discard))
    var env = initTable[string, string]()
    env["TELEGRAM_BOT_TOKEN"] = "tok"
    let res = sup.reconcile(env, @["tg"], statusOk)
    assert not res["tg"].ok
    assert res["tg"].message.len > 0

  test "a status raising a Defect becomes an error report":
    var sup = newSupervisor({"tg": StarterFn(
      proc(): bool {.closure.} = true)},
      {"tg": @["TELEGRAM_BOT_TOKEN"]},
      StopFn(proc(key: string) {.closure.} = discard))
    sup.running["tg"] = true
    let badStatus: StatusFn = proc(key: string): GatewayReport {.closure.} =
      discard defectIndex()
      GatewayReport(ok: true)
    let (present, rep) = sup.supervisorStatus("tg", badStatus)
    assert present
    assert not rep.ok
    assert rep.message.len > 0

  test "a stop raising a Defect never blocks the rest of shutdown":
    var sup = newSupervisor({"tg": StarterFn(
      proc(): bool {.closure.} = true)},
      {"tg": @["TELEGRAM_BOT_TOKEN"]},
      StopFn(proc(key: string) {.closure.} =
        if key == "tg": discard defectIndex()))
    sup.running["tg"] = true
    sup.running["wa"] = true
    sup.supervisorShutdown()
    assert sup.running.len == 0

suite "FAILOPEN langmem seams":
  test "a query seam raising a Defect reads as a miss":
    let c = newLangMemClient("sk-test",
      pgDsn = "postgres://u:p@localhost:5432/waku",
      query = proc(sql: string, args: seq[string], expectRows: bool):
          PgAnswer {.closure.} =
        discard defectIndex()
        PgAnswer(ok: true))
    let (found, _) = c.get("some-key")
    assert not found

  test "an embedder raising a Defect reads as a failed add":
    let c = newLangMemClient("sk-test",
      embedTexts = proc(texts: seq[string]): EmbedBatch {.closure.} =
        discard defectIndex()
        EmbedBatch(ok: true))
    assert not c.add("Alex", "sailing", "user")

suite "FAILOPEN gather safeScan":
  test "a scan raising a Defect collapses to the unavailable text":
    let fallback = %*{"web_text": ""}
    let outp = safeScan(fallback, proc(): JsonNode {.closure.} =
      discard defectIndex()
      newJObject())
    assert outp["web_text"].getStr().startsWith("unavailable (IndexDefect:")

suite "FAILOPEN worker_brief":
  test "a brief raising a Defect answers the one error line":
    let task = makeTaskLine("t_a", "t_b", "brief me", "", 1000, 1)
    let fake: BriefFn = proc(): JsonNode {.closure.} =
      discard defectIndex()
      newJObject()
    let lines = runBriefWorker(task, fake)
    assert lines.len == 1
    assert lines[0]["type"].getStr() == "error"
    assert lines[0]["payload"]["message"].getStr().startsWith("brief failed:")

suite "FAILOPEN hostfns C boundary":
  test "llmComplete answers an error envelope when the client defects":
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      discard defectIndex()
      newJObject())
    var reg: ToolRegistry
    let scope = newHostScope(client, reg, "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "x"}, @["llm"])
    let ans = parseJson($table.llmComplete(handle, """{"model":"m"}"""))
    endHostCall(handle)
    assert ans["ok"].getBool() == false
    assert ans["error"].getStr().startsWith("IndexDefect:")

  test "toolCall answers the tool's error text when the tool defects":
    var reg: ToolRegistry
    reg.register(Tool(name: "defecttool", description: "d",
      inputSchema: %*{}, fn: proc(args: JsonNode): string {.closure.} =
        discard defectIndex()
        "never"))
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      newJObject())
    let scope = newHostScope(client, reg, "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    beginHostCall(handle, %*{"message": "x"}, @["tool"])
    let ans = parseJson($table.toolCall(handle, "defecttool", "{}"))
    endHostCall(handle)
    assert ans["ok"].getBool() == true
    assert ans["value"].getStr().startsWith("Error running defecttool:")

  test "stateKeys tolerates a nil state":
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      newJObject())
    var reg: ToolRegistry
    let scope = newHostScope(client, reg, "m")
    installHostScope(scope)
    let table = hostFns(scope)
    let handle = nextHostHandle()
    var noState: JsonNode
    beginHostCall(handle, noState, @[])
    let ans = parseJson($table.stateKeys(handle, """["a"]"""))
    endHostCall(handle)
    assert ans["ok"].getBool() == true
    assert ans["value"]["a"].kind == JNull

suite "FAILOPEN episodes":
  test "a huge numeric id is a miss, never an exception":
    let home = freshHome("waku-jsonshape-episodes")
    let db = connectDb(home)
    let store = sqliteEpisodeStore(db)
    assert not store.delete(repeat("9", 40))
    assert not store.delete("12a")
    assert not store.delete("")
    db.close()
    removeDir(home)

suite "FAILOPEN app receipt":
  test "junk turn events do not cost the turn its reply or receipt":
    let home = freshHome("waku-failopen-receipt")
    let db = connectDb(home)
    let client = LlmClient(create: proc(req: JsonNode): JsonNode {.closure.} =
      %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
          "content": [{"type": "text", "text": "hello"}]})
    let settings = Settings(provider: "openai", apiKey: "", model: "m",
      home: home, smallModel: "mini", maxIterations: 10, maxTokens: 8192,
      historyTurns: 12, consolidateEvery: 0)
    var w = newWaku(settings, client, db)
    w.tracer.silent = true
    # Malformed-but-copyable events ride into the receipt builder; the
    # turn and its receipt survive them.
    w.afterTurn = proc(n: Observer) {.closure.} =
      n("report", %5)
      n("llm", %*{"usage": 5})
    let res = w.respond("hi")
    assert res.reply == "hello"
    assert res.receipt.kind == JObject
    db.close()
    removeDir(home)
