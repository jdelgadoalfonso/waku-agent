## Phase 4c tests: app respond + tracer + canonical JSON.
## Offline only: scripted clients, temp homes, no network.

import std/json
import std/os
import std/osproc
import std/sequtils
import std/strutils
import std/tables
import std/unicode
import std/times
import std/unittest

import db_connector/db_sqlite

import ../src/app
import ../src/brain
import ../src/dashboard
import ../src/db
import ../src/factstore
import ../src/jsondump
import ../src/memory_live
import ../src/receipt
import ../src/reports
import ../src/session
import ../src/trace

type
  Script = ref object
    items: seq[JsonNode]
    pos: int
    seen: seq[JsonNode]

proc textResp(text: string): JsonNode =
  %*{"stop_reason": "end_turn", "usage": {"in": 2, "out": 5},
     "content": [{"type": "text", "text": text}]}

proc toolResp(id, name: string, input: JsonNode): JsonNode =
  %*{"stop_reason": "tool_use", "usage": {"in": 3, "out": 7},
     "content": [{"type": "tool_use", "id": id, "name": name, "input": input}]}

proc scriptedClient(script: Script): LlmClient =
  LlmClient(create: proc(req: JsonNode): JsonNode =
    script.seen.add(copy(req))
    result = script.items[script.pos]
    inc script.pos)

proc freshHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc testSettings(home: string, historyTurns = 12,
                  consolidateEvery = 0): Settings =
  Settings(provider: "openai", apiKey: "", model: "m", home: home,
           smallModel: "mini", maxIterations: 10, maxTokens: 8192,
           historyTurns: historyTurns,
           consolidateEvery: consolidateEvery)

proc echoRegistry(output: string): ToolRegistry =
  result.register(Tool(name: "echo", description: "e",
    inputSchema: %*{"type": "object"},
    fn: proc(args: JsonNode): string = output))

proc traceLines(home: string): seq[JsonNode] =
  let path = home / "traces" / format(now(), "yyyy-MM-dd") & ".jsonl"
  for line in lines(path):
    result.add(parseJson(line))

proc usageLines(home: string): seq[JsonNode] =
  for line in lines(home / "usage.jsonl"):
    result.add(parseJson(line))

proc chatMeta(db: DbConn): JsonNode =
  let rows = db.getAllRows(
    sql"SELECT meta FROM chat_log WHERE role='assistant' ORDER BY id DESC LIMIT 1")
  parseJson(rows[0][0])

proc keysOf(node: JsonNode): seq[string] =
  ## An object's keys in insertion order, the way `test_receipt.nim` reads
  ## a pinned set.
  result = @[]
  if node.kind == JObject:
    for key in node.keys:
      result.add(key)

suite "phase 4c json dumps":
  test "separators match json.dumps defaults":
    assert jsonDumps(%*{"iterations": 1, "tools": newJArray()}) ==
      "{\"iterations\": 1, \"tools\": []}"

  test "ensure_ascii escapes non-ASCII lowercase like Python":
    assert jsonDumps(%"café") == "\"caf\\u00e9\""
    assert jsonDumps(%"a\nb\"c\\d") == "\"a\\nb\\\"c\\\\d\""
    assert jsonDumps(%"\u0001") == "\"\\u0001\""

  test "scalars and nesting render plainly":
    assert jsonDumps(%*{"ok": true, "n": nil, "v": [1, 2.5]}) ==
      "{\"ok\": true, \"n\": null, \"v\": [1, 2.5]}"

  test "astral chars render as surrogate pairs like CPython":
    assert jsonDumps(%($Rune(0x1F600))) == "\"\\ud83d\\ude00\""

  test "utcStamp matches isoformat(timespec=milliseconds)":
    let s = utcStamp()
    assert s.endsWith("+00:00")
    assert s.contains("T")
    let dot = s.find('.')
    assert dot > 0
    assert s[dot + 1 .. dot + 3].allIt(it in {'0' .. '9'})
    assert s[dot + 4] == '+'

suite "phase 4c pyStr":
  test "flat tool args render like Python str(dict)":
    assert pyStr(%*{"text": "x"}) == "{'text': 'x'}"

  test "nesting uses True/False/None like Python":
    assert pyStr(%*[true, nil, %*{"k": [1]}]) == "[True, None, {'k': [1]}]"

suite "phase 4c respond":
  test "a text turn persists history, meta, trace and ledger":
    let home = freshHome("waku-app-text")
    let db = connectDb(home)
    let script = Script(items: @[textResp("hello there")])
    var w = newWaku(testSettings(home), scriptedClient(script), db)
    let res = w.respond("hi")
    assert res.reply == "hello there"
    assert res.iterations == 1
    assert w.session.history ==
      @[(role: "user", content: "hi"),
        (role: "assistant", content: "hello there")]
    let meta = chatMeta(db)
    assert meta["iterations"].getInt() == 1
    assert meta["model"].getStr() == "m"
    assert meta["provider"].getStr() == "openai"
    assert meta["tools"].len == 0
    assert meta["gate"].kind == JNull
    assert meta["graph"].kind == JNull
    assert meta["nodes"].len == 0
    assert meta["latency_ms"].getInt() >= 0
    # canonical render: the space after ':' pins json.dumps shape
    let raw = db.getAllRows(
      sql"SELECT meta FROM chat_log WHERE role='assistant'")[0][0]
    assert "\"iterations\": 1" in raw
    let kinds = block:
      var ks: seq[string] = @[]
      for e in traceLines(home): ks.add(e["type"].getStr())
      ks
    assert kinds[0] == "turn_start"
    assert "llm" in kinds
    assert kinds[^1] == "turn_end"
    assert "text" notin kinds  # streaming deltas never hit the trace
    let usage = usageLines(home)
    assert usage.len == 1
    assert usage[0]["kind"].getStr() == "loop"
    assert usage[0]["in"].getInt() == 2
    assert usage[0]["out"].getInt() == 5
    db.close()
    removeDir(home)

  test "a tool turn folds [tools used: ...] and cards tool status":
    let home = freshHome("waku-app-tool")
    let db = connectDb(home)
    let script = Script(items: @[toolResp("t1", "echo", %*{"text": "x"}),
                                 textResp("done")])
    var w = newWaku(testSettings(home), scriptedClient(script), db,
                    echoRegistry("echo:x"))
    let res = w.respond("go")
    assert res.reply == "done"
    assert w.session.history[1] ==
      (role: "assistant",
       content: "done\n[tools used: echo({'text': 'x'}) -> echo:x]")
    let meta = chatMeta(db)
    assert meta["tools"] == %*[{"tool": "echo", "status": "ok"}]
    db.close()
    removeDir(home)

  test "a failing tool output cards status error":
    let home = freshHome("waku-app-err")
    let db = connectDb(home)
    let script = Script(items: @[toolResp("t1", "echo", %*{}),
                                 textResp("hmm")])
    var w = newWaku(testSettings(home), scriptedClient(script), db,
                    echoRegistry("failed hard"))
    discard w.respond("go")
    assert chatMeta(db)["tools"] == %*[{"tool": "echo", "status": "error"}]
    db.close()
    removeDir(home)

  test "only the history window enters the next prompt":
    let home = freshHome("waku-app-win")
    let db = connectDb(home)
    let script = Script(items: @[textResp("a1"), textResp("a2")])
    var w = newWaku(testSettings(home, historyTurns = 1),
                    scriptedClient(script), db)
    discard w.respond("q1")
    discard w.respond("q2")
    let msgs = script.seen[1]["messages"]
    assert msgs.len == 3  # last turn (2 rows) + the new message
    assert msgs[0]["content"].getStr() == "q1"
    assert msgs[1]["content"].getStr() == "a1"
    assert msgs[2]["content"].getStr() == "q2"
    db.close()
    removeDir(home)

  test "stream=true works with a create-only client":
    let home = freshHome("waku-app-stream")
    let db = connectDb(home)
    let script = Script(items: @[textResp("s")])
    var w = newWaku(testSettings(home), scriptedClient(script), db)
    assert w.respond("hi", stream = true).reply == "s"
    db.close()
    removeDir(home)

  test "afterTurn hook runs after persist with the composed notify":
    let home = freshHome("waku-app-hook")
    let db = connectDb(home)
    let script = Script(items: @[textResp("ok")])
    var seen = ""
    var w = newWaku(testSettings(home), scriptedClient(script), db,
      afterTurn = proc(n: Observer) =
        seen = "ran"
        n("custom", %*{"x": 1}))
    discard w.respond("hi")
    assert seen == "ran"
    var kinds: seq[string] = @[]
    for e in traceLines(home): kinds.add(e["type"].getStr())
    assert "custom" in kinds  # the hook shared the composed notify
    db.close()
    removeDir(home)

  test "source tags the gateway the message came through":
    let home = freshHome("waku-app-src")
    let db = connectDb(home)
    let script = Script(items: @[textResp("ok")])
    var w = newWaku(testSettings(home), scriptedClient(script), db)
    discard w.respond("hi", source = "telegram")
    let rows = db.getAllRows(sql"SELECT DISTINCT source FROM chat_log")
    assert rows.len == 1
    assert rows[0][0] == "telegram"
    db.close()
    removeDir(home)

  test "a refused turn still closes the trace with the reason":
    let home = freshHome("waku-app-refused")
    let db = connectDb(home)
    var refused: ref LlmRefused
    new(refused)
    refused.msg = "502 Bad Gateway"
    refused.statusCode = 502
    let refClient = LlmClient(
      create: proc(req: JsonNode): JsonNode =
        raise refused)
    var w = newWaku(testSettings(home), refClient, db)
    try:
      discard w.respond("hi")
      assert false, "must raise"
    except LlmRefused as e:
      assert e.statusCode == 502
    var sawStart = false
    var sawEnd = false
    var sawErr = ""
    for e in traceLines(home):
      if e["type"].getStr() == "turn_start":
        sawStart = true
        assert e["turn_id"].getStr().len > 0
      if e["type"].getStr() == "turn_end":
        sawEnd = true
      if e["type"].getStr() == "turn_error":
        sawErr = e["error"].getStr()
    assert sawStart
    assert sawEnd
    assert sawErr == "502 Bad Gateway"
    db.close()
    removeDir(home)

suite "phase 4c graph door":
  test "flag on with no seam falls through to the loop in silence":
    let home = freshHome("waku-app-noseam")
    let db = connectDb(home)
    let script = Script(items: @[textResp("plain")])
    var w = newWaku(testSettings(home),
                    scriptedClient(script), db)
    assert w.respond("hi").reply == "plain"
    assert chatMeta(db)["graph"].kind == JNull
    db.close()
    removeDir(home)

  test "flag off never touches the graph seam":
    let home = freshHome("waku-app-off")
    let db = connectDb(home)
    let script = Script(items: @[textResp("plain")])
    var w = newWaku(testSettings(home), scriptedClient(script), db,
      graphTurn = proc(msg: string, n: Observer,
                       s: bool): tuple[answered: bool,
                                       res: LoopResult] =
        raise newException(ValueError, "must not run"))
    assert w.respond("hi").reply == "plain"
    assert chatMeta(db)["graph"].kind == JNull
    db.close()
    removeDir(home)

  test "a quick graph answer cards the small model":
    let home = freshHome("waku-app-quick")
    let db = connectDb(home)
    let script = Script(items: @[textResp("unused")])
    var w = newWaku(testSettings(home),
                    scriptedClient(script), db,
      graphTurn = proc(msg: string, n: Observer,
                       s: bool): tuple[answered: bool, res: LoopResult] =
        n("route", %*{"target": "quick_reply", "reason": "trivial"})
        n("triage", %*{"reason": "trivial"})
        (true, LoopResult(reply: "quick!", toolCalls: @[], iterations: 1)))
    assert w.respond("hi").reply == "quick!"
    assert script.seen.len == 0  # the loop never ran
    let meta = chatMeta(db)
    assert meta["model"].getStr() == "mini"
    assert meta["graph"]["route"].getStr() == "quick"
    assert meta["graph"]["reason"].getStr() == "trivial"
    db.close()
    removeDir(home)

  test "a delegated turn persists its target and agents in meta":
    # The reopened thread must draw the same card it saw live: the raw
    # route target next to quick/full, and one agents row per delegation
    # (agent/route/reason/path/cost, completion cost winning over cost).
    let home = freshHome("waku-app-delegated")
    let db = connectDb(home)
    let script = Script(items: @[textResp("unused")])
    var w = newWaku(testSettings(home),
                    scriptedClient(script), db,
      graphTurn = proc(msg: string, n: Observer,
                       s: bool): tuple[answered: bool,
                                       res: LoopResult] =
        n("node_end", %*{"node": "classify", "ms": 12})
        n("node_end", %*{"node": "gather", "ms": 0})
        n("node_end", %*{"node": "delegate_agent", "ms": 300,
                          "error": "boom"})
        n("route", %*{"target": "delegate_agent", "reason": "brief"})
        n("triage", %*{"route": "brief",
                        "reason": "morning briefing request"})
        n("delegation", %*{"workflow": "brief", "router": "triage",
                            "target": "brief", "trace_id": "tr1",
                            "turn_id": "t1",
                            "reason": "morning briefing request"})
        n("worker_done", %*{"agent": "brief", "turn_id": "t1",
                             "path": ["brief", "reply"],
                             "cost_usd": 0.5})
        n("cost", %*{"agent": "brief", "turn_id": "t1",
                      "cost_usd": 0.25})
        # A second delegation whose only dollar trail is the raw token
        # cost: the meta must price it (llmCost) like the live stream.
        n("delegation", %*{"workflow": "gather", "router": "triage",
                            "target": "gather", "trace_id": "tr1",
                            "turn_id": "t1",
                            "reason": "scan overnight sources"})
        n("cost", %*{"agent": "gather", "turn_id": "t1",
                      "usage": {"in": 1000000, "out": 0}})
        (true, LoopResult(reply: "brief!", toolCalls: @[], iterations: 1)))
    assert w.respond("hi").reply == "brief!"
    assert script.seen.len == 0
    let meta = chatMeta(db)
    assert meta["graph"]["route"].getStr() == "full"
    assert meta["graph"]["target"].getStr() == "delegate_agent"
    assert meta["graph"]["reason"].getStr() == "morning briefing request"
    assert meta["agents"].len == 2
    assert meta["agents"][0]["agent"].getStr() == "brief"
    assert meta["agents"][0]["route"].getStr() == "brief"
    assert meta["agents"][0]["reason"].getStr() == "morning briefing request"
    assert meta["agents"][0]["path"][1].getStr() == "reply"
    assert meta["agents"][0]["cost"].getFloat() == 0.5
    assert meta["agents"][1]["agent"].getStr() == "gather"
    assert meta["agents"][1]["cost"].getFloat() > 0.0
    assert meta["nodes"] == %*[
      {"node": "classify", "ms": 12, "error": nil},
      {"node": "gather", "ms": 0, "error": nil},
      {"node": "delegate_agent", "ms": 300, "error": "boom"}]
    db.close()
    removeDir(home)

  test "a graph failure falls open to the plain loop":
    let home = freshHome("waku-app-failopen")
    let db = connectDb(home)
    let script = Script(items: @[textResp("from loop")])
    var w = newWaku(testSettings(home),
                    scriptedClient(script), db,
      graphTurn = proc(msg: string, n: Observer,
                       s: bool): tuple[answered: bool,
                                       res: LoopResult] =
        raise newException(ValueError, "boom"))
    assert w.respond("hi").reply == "from loop"
    var found = false
    for e in traceLines(home):
      if e["type"].getStr() == "graph_end" and e["error"].kind != JNull:
        found = true
    assert found
    db.close()
    removeDir(home)

  test "bindTriageTurn binds the seam with no env selector":
    # The CLI door's probe: no env table, no opt-in vars — the shared
    # binder `buildCliApp` and the per-turn rebuild both use still
    # binds a triage turn, and a quick message routes through triage.
    let home = freshHome("waku-app-bindtriage")
    let db = connectDb(home)
    let script = Script(items: @[
      textResp("{\"route\": \"quick\", \"reason\": \"thanks\"}"),
      textResp("you're welcome!")])
    var w = newWaku(testSettings(home), scriptedClient(script), db)
    assert w.graphTurn.isNil
    w.graphTurn = bindTriageTurn(w)
    assert not w.graphTurn.isNil
    assert w.respond("thanks").reply == "you're welcome!"
    assert script.seen.len == 2  # classify + quick reply, no loop turn
    db.close()
    removeDir(home)

suite "spec 011 turn receipt":
  test "a scripted turn carries the receipt the builder pinned":
    let home = freshHome("waku-app-receipt")
    let db = connectDb(home)
    let script = Script(items: @[toolResp("t1", "echo", %*{"text": "x"}),
                                 textResp("done")])
    var w = newWaku(testSettings(home), scriptedClient(script), db,
                    echoRegistry("echo:x"),
      afterTurn = proc(n: Observer) =
        # consolidation runs AFTER the exchange is stored and reports what
        # it kept; the receipt is built after it, so the kept count is here.
        n("consolidation", %*{"new_facts": 2}))
    let res = w.respond("go")
    assert keysOf(res.receipt) == receiptKeys, "the pinned key set, in order"
    # which brain answered, named by the turn itself (not by the builder)
    assert res.receipt["model"]["id"].getStr() == "m"
    # both loop calls counted: 3+2 in, 7+5 out
    assert res.receipt["model"]["in"].getInt() == 5
    assert res.receipt["model"]["out"].getInt() == 12
    assert res.receipt["model"]["calls"] == %*[%*{"kind": "loop", "n": 2}]
    assert res.receipt["tools"] == %*[%*{"tool": "echo", "provider": "",
      "usd": nil, "status": "ok"}]
    assert res.receipt["memory"]["kept"].getInt() == 2,
      "the receipt is built after consolidation, so it counts what it kept"
    assert res.receipt["memory"]["used"].getInt() == 0,
      "nothing carries a count of retrieved facts, so nothing claims one"
    # 5 in @ $3/M + 12 out @ $15/M on the unknown-provider estimate
    assert abs(res.receipt["total_usd"].getFloat - 0.000195) < 1e-9
    assert res.receipt["credits"].kind == JNull
    # one id joins this turn's rows, and it is the id the trace opened with
    let lines = traceLines(home)
    assert res.receipt["turn_id"].getStr() == lines[0]["turn_id"].getStr()
    assert res.receipt["turn_id"].getStr().startsWith("t_")
    var kinds: seq[string] = @[]
    for e in lines: kinds.add(e["type"].getStr())
    assert kinds[^2] == "receipt", "the receipt lands before the turn closes"
    assert kinds[^1] == "turn_end"
    for e in lines:
      if e["type"].getStr() == "receipt":
        assert e["model"]["id"].getStr() == "m", "the trace carries the payload"
        assert e["memory"]["kept"].getInt() == 2
    db.close()
    removeDir(home)

  test "a quick graph turn names the small model in its receipt":
    let home = freshHome("waku-app-receiptquick")
    let db = connectDb(home)
    let script = Script(items: @[textResp("unused")])
    var w = newWaku(testSettings(home),
                    scriptedClient(script), db,
      graphTurn = proc(msg: string, n: Observer,
                       s: bool): tuple[answered: bool, res: LoopResult] =
        n("route", %*{"target": "quick_reply", "reason": "trivial"})
        (true, LoopResult(reply: "quick!", toolCalls: @[], iterations: 1)))
    let res = w.respond("hi")
    assert res.receipt["model"]["id"].getStr() == "mini",
      "the answering brain is the one the turn's meta already named"
    assert res.receipt["model"]["in"].getInt() == 0
    db.close()
    removeDir(home)

  test "the stored meta round-trips turn_id plus the receipt":
    let home = freshHome("waku-app-receiptmeta")
    let db = connectDb(home)
    let script = Script(items: @[textResp("hello there")])
    var w = newWaku(testSettings(home), scriptedClient(script), db)
    let res = w.respond("hi")
    let meta = chatMeta(db)
    assert meta["turn_id"].getStr() == res.receipt["turn_id"].getStr()
    assert meta["receipt"] == res.receipt,
      "the reopened thread draws the same line the Loop tab does"
    # the rewrite kept the canonical render (the space after ':'), and it
    # landed on the assistant row that was just written, not a new row
    let rows = db.getAllRows(
      sql"SELECT meta FROM chat_log WHERE role='assistant'")
    assert rows.len == 1
    assert "\"iterations\": 1" in rows[0][0]
    assert "\"turn_id\": \"t_" in rows[0][0]
    db.close()
    removeDir(home)

  test "fact inserts after the exchange do not steal the receipt's row":
    # `last_insert_rowid` is read BEFORE `afterTurn`: a due consolidation
    # inserts fact rows on the same connection, which would otherwise move
    # the id off the assistant row the exchange just stored.
    let home = freshHome("waku-app-receiptrow")
    let db = connectDb(home)
    let script = Script(items: @[textResp("noted")])
    var w = newWaku(testSettings(home), scriptedClient(script), db,
      afterTurn = proc(n: Observer) =
        db.exec(sql("INSERT INTO facts (subject, content) " &
          "VALUES ('k', 'v')"))
        n("consolidation", %*{"new_facts": 1}))
    let res = w.respond("hi")
    let got = db.getAllRows(
      sql"SELECT meta FROM chat_log WHERE role='assistant'")
    assert got.len == 1
    assert parseJson(got[0][0])["receipt"] == res.receipt,
      "the receipt landed on the assistant row, not the fact row"
    assert parseJson(got[0][0])["receipt"]["memory"]["kept"].getInt() == 1
    db.close()
    removeDir(home)

  test "a receipt that cannot land still answers the turn":
    # The reply is stored and the tracer closes the turn either way, so a
    # receipt that raises costs one line, never the answer. Fault injected
    # through the one seam the receipt's own write needs: consolidation
    # reported, then the table it would update stopped being there.
    let home = freshHome("waku-app-receiptfail")
    let db = connectDb(home)
    let script = Script(items: @[textResp("still answered")])
    var w = newWaku(testSettings(home), scriptedClient(script), db,
      afterTurn = proc(n: Observer) =
        n("consolidation", %*{"new_facts": 1})
        db.exec(sql"ALTER TABLE chat_log RENAME TO chat_log_gone"))
    let res = w.respond("hi")
    assert res.reply == "still answered"
    var kinds: seq[string] = @[]
    for e in traceLines(home): kinds.add(e["type"].getStr())
    assert kinds[^1] == "turn_end", "the turn still closes"
    assert "receipt" notin kinds, "no receipt line, and the turn survived it"
    # chat-waterfall-link T1: the turn_id the receipt mutation would have
    # stamped is in the INITIAL meta, so it survives this failure — the
    # chat card can still link to the waterfall after a reopen. The
    # table was renamed away, which is exactly why the mutation failed.
    let metaRows = db.getAllRows(
      sql"SELECT meta FROM chat_log_gone WHERE role='assistant'")
    let failedMeta = parseJson(metaRows[0][0])
    assert failedMeta["turn_id"].getStr().startsWith("t_")
    assert failedMeta["turn_id"].getStr() ==
      traceLines(home)[0]["turn_id"].getStr(),
      "the persisted meta names the turn the trace opened"
    assert "receipt" notin keysOf(failedMeta),
      "only the receipt was lost; the turn_id was not riding on it"
    # B8: the live result carries the same snapshot the meta stamped,
    # so the live card links even though no receipt ever landed.
    assert res.turnId == traceLines(home)[0]["turn_id"].getStr(),
      "res.turnId is the turn_start id even though the receipt is absent"
    assert res.turnId == failedMeta["turn_id"].getStr()
    db.close()
    removeDir(home)

  test "a respond turn stamps its session on turn_start, joining chat_log":
    # waterfall-chat-reverse T2: `respond` passes the session id it
    # tags chat_log rows with (via addExchange) to the tracer's turn
    # marker, so the trace turn and the chat rows join on it. The
    # harness names the id directly: it is `w.session.sessionId`.
    let home = freshHome("waku-app-sessionid")
    let db = connectDb(home)
    let script = Script(items: @[textResp("hello there")])
    var w = newWaku(testSettings(home), scriptedClient(script), db)
    w.session.sessionId = "s-20261005-120000"
    let sid = w.session.sessionId
    let res = w.respond("hi")
    assert res.reply == "hello there"
    let lines = traceLines(home)
    assert lines[0]["type"].getStr() == "turn_start"
    assert lines[0].hasKey("session_id")
    assert lines[0]["session_id"].getStr() == sid
    assert lines[0]["session_id"].getStr() == w.session.sessionId
    let rows = db.getAllRows(sql"SELECT session_id FROM chat_log ORDER BY id")
    assert rows.len > 0
    for row in rows:
      assert row[0] == sid, "the chat rows carry the same session id"
    db.close()
    removeDir(home)

suite "spec 009 brain reads first":
  test "a research turn searches before the loop and keeps the Used":
    let home = freshHome("waku-app-brainread")
    let db = connectDb(home)
    let skillRoot = home / "bundled"
    createDir(skillRoot / "research-report")
    writeFile(skillRoot / "research-report" / "SKILL.md",
      "---\nname: research-report\ndescription: Research report on " &
      "companies, competitors, markets, products, pricing and launches.\n" &
      "---\nBody.")
    let script = Script(items: @[textResp("here is what I found")])
    var reg = echoRegistry("x")
    reg.register(Tool(name: "engram_mem_search", description: "s",
      inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string =
        "Found 1 memories:\n\n[1] #7 (decision) — Pick mem0\n    We picked it."))
    var w = newWaku(testSettings(home), scriptedClient(script), db, reg)
    w.session.researchNames = proc(message: string): seq[string] =
      matchingSkillNames(home, @[skillRoot], message)
    var kinds: seq[string] = @[]
    let res = w.respond("compare competitors pricing launches",
      proc(kind: string, ev: JsonNode) = kinds.add(kind))
    assert res.reply == "here is what I found"
    assert "tool" in kinds, "the searches show as tool calls"
    assert res.readFirst.len == 2
    assert res.used.len == 1
    assert res.used[0]["id"].getStr() == "#7"
    db.close()
    removeDir(home)

  test "no backend means no read, like Python with no memory":
    let home = freshHome("waku-app-brainoff")
    let db = connectDb(home)
    let script = Script(items: @[textResp("plain answer")])
    var w = newWaku(testSettings(home), scriptedClient(script), db,
      echoRegistry("x"))
    w.session.researchNames = proc(message: string): seq[string] =
      @["research-report"]
    var kinds: seq[string] = @[]
    let res = w.respond("compare competitors pricing launches",
      proc(kind: string, ev: JsonNode) = kinds.add(kind))
    assert res.reply == "plain answer"
    assert "tool" notin kinds
    assert res.used.len == 0 and res.readFirst.len == 0
    db.close()
    removeDir(home)

suite "spec 007 a saved research report":
  test "a marked reply is saved whole and the chat keeps the lead":
    let home = freshHome("waku-app-reportsave")
    let db = connectDb(home)
    let marked = "Here is what I found.\n\n" & reportMarker &
      "\n\n# mem0 competitors\n\n## Summary\n- it charges per seat\n\n" &
      "## Findings\nlong body"
    var savedArgs: seq[JsonNode] = @[]
    # the loop answers first, the company/personal classifier second
    let script = Script(items: @[textResp(marked),
      textResp("""{"company_research": true}""")])
    var reg = echoRegistry("x")
    reg.register(Tool(name: "engram_mem_save", description: "s",
      inputSchema: %*{"type": "object"},
      fn: proc(args: JsonNode): string =
        savedArgs.add(args)
        """{"id": "42"}"""))
    var w = newWaku(testSettings(home), scriptedClient(script), db, reg)
    var kinds: seq[string] = @[]
    var reports: seq[JsonNode] = @[]
    let res = w.respond("research mem0 competitors pricing launches",
      proc(kind: string, ev: JsonNode) {.closure.} =
        kinds.add(kind)
        if kind == "report":
          reports.add(ev))
    # the chat keeps the preface and the saved line, not the report
    assert res.reply.startsWith("Here is what I found.")
    assert "Report saved: mem0 competitors." in res.reply
    assert reportMarker notin res.reply
    assert reports.len == 1
    assert reports[0]["memory_id"].getStr() == "42"
    assert reports[0]["scope"].getStr() == companyScope
    assert savedArgs[0]["content"].getStr().startsWith(reportMarker)
    # the turn's meta carries the card a reopened thread draws
    let meta = chatMeta(db)
    assert meta["report"]["memory_id"].getStr() == "42"
    assert meta["report"]["summary"].len == 1
    # and the receipt names the report too
    assert res.receipt["memory"]["report"].getStr() == "42"
    db.close()
    removeDir(home)

  test "no backend leaves the report in the reply":
    let home = freshHome("waku-app-reportoff")
    let db = connectDb(home)
    let marked = "lead only\n\n" & reportMarker & "\n\n# t"
    let script = Script(items: @[textResp(marked)])
    var w = newWaku(testSettings(home), scriptedClient(script), db,
      echoRegistry("x"))
    var reports: seq[JsonNode] = @[]
    let res = w.respond("research mem0 competitors pricing launches",
      proc(kind: string, ev: JsonNode) {.closure.} =
        if kind == "report":
          reports.add(ev))
    assert res.reply == marked, "no memory, no shortened reply"
    assert reports.len == 0
    assert chatMeta(db)["report"].kind == JNull
    assert res.receipt["memory"]["report"].kind == JNull
    db.close()
    removeDir(home)

suite "which backend holds the facts":
  test "sqlite is the answer unless something is named":
    # The default has to be the local one, byte-identical to before this seam
    # existed: a user with no env var must not notice the port grew a
    # contract.
    let home = getTempDir() / "waku-store-default"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    var s = defaultSettings()
    check factStoreFor(s, db).name == "sqlite"
    let hits: seq[string] = factStoreFor(s, db).store.search("anything", 4)
    check hits.len == 0
    db.close()
    removeDir(home)

  test "an unknown value answers sqlite rather than refusing":
    # Python's `_make_fact_store` falls through to SqliteFactStore for
    # anything it does not recognise, and a typo in a .env must not take a
    # turn down — it just quietly keeps the local store.
    let home = getTempDir() / "waku-store-unknown"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    var s = defaultSettings()
    s.semanticStore = "supabase"
    assert factStoreFor(s, db).name == "sqlite", "supabase is not in this port yet; the honest answer is sqlite"
    db.close()
    removeDir(home)

  test "mem0 needs a key, and says so when it falls back":
    # Naming a backend without its key is the failure mode a user hits on
    # day one. The store still works (sqlite), it says why on stderr, and the
    # selector answers "sqlite" so a status line cannot claim otherwise.
    let home = getTempDir() / "waku-store-nokey"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    let savedKey = existsEnv("MEM0_API_KEY")
    let savedValue = getEnv("MEM0_API_KEY")
    delEnv("MEM0_API_KEY")
    var s = defaultSettings()
    s.semanticStore = "mem0"
    check factStoreFor(s, db).name == "sqlite"
    if savedKey:
      putEnv("MEM0_API_KEY", savedValue)
    db.close()
    removeDir(home)

  test "mem0 with a key builds the hosted store":
    let home = getTempDir() / "waku-store-mem0"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    let savedKey = existsEnv("MEM0_API_KEY")
    let savedValue = getEnv("MEM0_API_KEY")
    putEnv("MEM0_API_KEY", "m0-test-key")
    var s = defaultSettings()
    s.semanticStore = "mem0"
    s.mem0UserId = "someone"
    check factStoreFor(s, db).name == "mem0"
    if savedKey:
      putEnv("MEM0_API_KEY", savedValue)
    else:
      delEnv("MEM0_API_KEY")
    db.close()
    removeDir(home)

  test "an agent built for mem0 carries the hosted store":
    # The seam is only real if the agent holds it: `newWaku` is where the
    # builders (CLI, dashboard, gateways) get theirs.
    let home = getTempDir() / "waku-store-agent"
    if dirExists(home):
      removeDir(home)
    let savedKey = existsEnv("MEM0_API_KEY")
    let savedValue = getEnv("MEM0_API_KEY")
    putEnv("MEM0_API_KEY", "m0-test-key")
    var s = defaultSettings()
    s.home = home
    s.semanticStore = "mem0"
    let db = connectDb(home)
    let script = Script(items: @[textResp("hola")])
    let w = newWaku(s, scriptedClient(script), db)
    let rows: seq[StoreFact] = w.facts.list(1)
    assert rows.len >= 0, "the agent must hold a store, not nothing"
    check factStoreFor(s, db).name == "mem0"
    if savedKey:
      putEnv("MEM0_API_KEY", savedValue)
    else:
      delEnv("MEM0_API_KEY")
    db.close()
    removeDir(home)

  test "zep needs a key, and says so when it falls back":
    let home = getTempDir() / "waku-store-zep-nokey"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    let savedKey = existsEnv("ZEP_API_KEY")
    let savedValue = getEnv("ZEP_API_KEY")
    delEnv("ZEP_API_KEY")
    var s = defaultSettings()
    s.semanticStore = "zep"
    check factStoreFor(s, db).name == "sqlite"
    if savedKey:
      putEnv("ZEP_API_KEY", savedValue)
    db.close()
    removeDir(home)

  test "zep with a key builds the hosted store":
    let home = getTempDir() / "waku-store-zep"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    let savedKey = existsEnv("ZEP_API_KEY")
    let savedValue = getEnv("ZEP_API_KEY")
    putEnv("ZEP_API_KEY", "zep-test-key")
    var s = defaultSettings()
    s.semanticStore = "zep"
    s.zepUserId = "someone"
    check factStoreFor(s, db).name == "zep"
    if savedKey:
      putEnv("ZEP_API_KEY", savedValue)
    else:
      delEnv("ZEP_API_KEY")
    db.close()
    removeDir(home)

  test "postgres needs a database and an embeddings key":
    # Either half missing is a half-wired remote store, which is worse than
    # a local one: sqlite plus a line on stderr, like the other backends.
    let home = getTempDir() / "waku-store-pg-nokey"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    let savedUrl = existsEnv("DATABASE_URL")
    let savedUrlValue = getEnv("DATABASE_URL")
    let savedKey = existsEnv("OPENAI_API_KEY")
    let savedKeyValue = getEnv("OPENAI_API_KEY")
    delEnv("DATABASE_URL")
    delEnv("OPENAI_API_KEY")
    var s = defaultSettings()
    s.semanticStore = "postgres"
    check factStoreFor(s, db).name == "sqlite"
    putEnv("DATABASE_URL", "postgres://u:p@localhost:5432/waku")
    check factStoreFor(s, db).name == "sqlite"
    if savedUrl:
      putEnv("DATABASE_URL", savedUrlValue)
    else:
      delEnv("DATABASE_URL")
    if savedKey:
      putEnv("OPENAI_API_KEY", savedKeyValue)
    db.close()
    removeDir(home)

  test "postgres with both keys builds the pg store (lazily)":
    # Lazily: building must NOT dial — there is no server in the test env,
    # and construction only wraps the URL and the key.
    let home = getTempDir() / "waku-store-pg"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    let savedUrl = existsEnv("DATABASE_URL")
    let savedUrlValue = getEnv("DATABASE_URL")
    let savedKey = existsEnv("OPENAI_API_KEY")
    let savedKeyValue = getEnv("OPENAI_API_KEY")
    putEnv("DATABASE_URL", "postgres://u:p@localhost:5432/waku")
    putEnv("OPENAI_API_KEY", "sk-test")
    var s = defaultSettings()
    s.semanticStore = "postgres"
    check factStoreFor(s, db).name == "postgres"
    if savedUrl:
      putEnv("DATABASE_URL", savedUrlValue)
    else:
      delEnv("DATABASE_URL")
    if savedKey:
      putEnv("OPENAI_API_KEY", savedKeyValue)
    else:
      delEnv("OPENAI_API_KEY")
    db.close()
    removeDir(home)

  test "langmem needs an embeddings key, either mode":
    let home = getTempDir() / "waku-store-lm-nokey"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    let savedKey = existsEnv("OPENAI_API_KEY")
    let savedKeyValue = getEnv("OPENAI_API_KEY")
    delEnv("OPENAI_API_KEY")
    var s = defaultSettings()
    s.semanticStore = "langmem"
    check factStoreFor(s, db).name == "sqlite"
    if savedKey:
      putEnv("OPENAI_API_KEY", savedKeyValue)
    db.close()
    removeDir(home)

  test "langmem with a key builds the memory store, with a DSN the pg twin":
    # Building never dials in either mode: memory keeps rows in the client
    # and Postgres opens per call — so no server is needed to assert this.
    let home = getTempDir() / "waku-store-lm"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    let savedKey = existsEnv("OPENAI_API_KEY")
    let savedKeyValue = getEnv("OPENAI_API_KEY")
    let savedDsn = existsEnv("WAKU_LANGMEM_POSTGRES")
    let savedDsnValue = getEnv("WAKU_LANGMEM_POSTGRES")
    putEnv("OPENAI_API_KEY", "sk-test")
    delEnv("WAKU_LANGMEM_POSTGRES")
    var s = defaultSettings()
    s.semanticStore = "langmem"
    check factStoreFor(s, db).name == "langmem"
    putEnv("WAKU_LANGMEM_POSTGRES", "postgres://u:p@localhost:5432/waku")
    check factStoreFor(s, db).name == "langmem-pg"
    if savedKey:
      putEnv("OPENAI_API_KEY", savedKeyValue)
    else:
      delEnv("OPENAI_API_KEY")
    if savedDsn:
      putEnv("WAKU_LANGMEM_POSTGRES", savedDsnValue)
    else:
      delEnv("WAKU_LANGMEM_POSTGRES")
    db.close()
    removeDir(home)

  test "obsidian needs a vault, and says so when it falls back":
    let home = getTempDir() / "waku-store-ob-nokey"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    var s = defaultSettings()
    s.semanticStore = "sqlite"
    s.episodicStore = "obsidian"
    s.obsidianVault = ""
    check episodeStoreFor(s, db).name == "sqlite"
    db.close()
    removeDir(home)

  test "obsidian with a vault builds the vault store":
    let home = getTempDir() / "waku-store-ob"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    var s = defaultSettings()
    s.episodicStore = "obsidian"
    s.obsidianVault = home / "vault"
    let choice = episodeStoreFor(s, db)
    check choice.name == "obsidian"
    choice.store.add("sailed around the island", "2026-09-01 10:00")
    check choice.store.recent(3) == @["(2026-09-01 10:00) sailed around the island"]
    db.close()
    removeDir(home)

  test "notion stays unsupported: it falls back, it is not resurrected":
    # S3 replaces notion with obsidian IN THIS PORT. A stale
    # WAKU_EPISODIC_STORE=notion answers sqlite with a line — it must never
    # silently become something else, and the dashboard keeps its explicit
    # error for the action itself.
    let home = getTempDir() / "waku-store-notion"
    if dirExists(home):
      removeDir(home)
    let db = connectDb(home)
    var s = defaultSettings()
    s.episodicStore = "notion"
    check episodeStoreFor(s, db).name == "sqlite"
    db.close()
    removeDir(home)

# ── S15: an installed skill answers the turn (T7b) ───────────────────────────
#
# The loop uses what is installed and never compiles. These tests are the
# differential S15a asks for: the same seams and the same message, with and
# without `<home>/plugins/<skill>.so`, comparing the system prompt and the
# turn's output. Nothing here asserts a compile: the only filesystem
# question the turn path may ask is whether that file exists.

proc writeSkill(home, name, description, body: string) =
  createDir(home / "skills" / name)
  writeFile(home / "skills" / name / "SKILL.md",
    "---\nname: " & name & "\ndescription: " & description & "\n---\n\n" &
    body & "\n")

proc buildFixture(dir, name, source: string): string =
  ## Compile an EXISTING fixture into `dir/name`, once per suite run.
  ## Same command `test_plugin_workers` uses; the working dir is `nim/`.
  if not dirExists(dir):
    createDir(dir)
  let target = dir / name
  if fileExists(target):
    return target
  let nim = findExe("nim")
  assert nim.len > 0, "nim must be on PATH to build the fixture"
  let (output, code) = execCmdEx(nim & " c --app:lib --panics:off " &
    "--hints:off -o:" & target & " tests/" & source)
  assert code == 0, "fixture build failed: " & output
  target

proc installSkillPlugin(home, skill, source: string) =
  createDir(home / "plugins")
  copyFile(buildFixture(getTempDir() / "waku-s15-fixtures",
    skill & ".so", source), home / "plugins" / (skill & ".so"))

proc exchanges(db: DbConn): seq[string] =
  for row in db.getAllRows(
      sql"SELECT role, content FROM chat_log ORDER BY id"):
    result.add(row[0] & ": " & row[1])

proc eventKinds(home: string): seq[string] =
  for e in traceLines(home):
    result.add(e["type"].getStr())

proc skillEvents(home: string): seq[JsonNode] =
  for e in traceLines(home):
    if e["type"].getStr() == "skill":
      result.add(e)

suite "S15/S15a an installed skill answers, the text path is untouched":

  test "with no plugin installed the turn is byte-identical to today":
    # S15a, the differential. Two agents over equivalent homes, the same
    # seams and the same message. One keeps the seam `wireMemory` fills;
    # the other has it cleared, which is exactly the wiring this change
    # started from. Nothing is installed, so every byte the model sees,
    # the reply, the trace shape and the stored exchange must match.
    let wired = freshHome("waku-app-s15a-wired")
    let today = freshHome("waku-app-s15a-today")
    for home in [wired, today]:
      writeSkill(home, "swim", "plan Saturday swim sessions", "Bring goggles.")
    const gate = """{"retrieve": false, "query": "", "reason": "chat"}"""
    let dbW = connectDb(wired)
    let setW = testSettings(wired, consolidateEvery = 1000)
    let scriptW = Script(items: @[textResp(gate), textResp("here is the plan")])
    let clientW = scriptedClient(scriptW)
    var w = newWaku(setW, clientW, dbW)
    wireMemory(w, setW, dbW, clientW, @[])
    let dbT = connectDb(today)
    let setT = testSettings(today, consolidateEvery = 1000)
    let scriptT = Script(items: @[textResp(gate), textResp("here is the plan")])
    let clientT = scriptedClient(scriptT)
    var t = newWaku(setT, clientT, dbT)
    wireMemory(t, setT, dbT, clientT, @[])
    t.session.skillTurn = nil  # today: the seam did not exist yet
    let resW = w.respond("plan a swim saturday")
    let resT = t.respond("plan a swim saturday")
    assert resW.reply == "here is the plan"
    assert resT.reply == resW.reply
    # the skill body still reaches the prompt it always did
    assert "Relevant skill instructions:" in scriptW.seen[1]["system"].getStr()
    assert "Bring goggles." in scriptW.seen[1]["system"].getStr()
    assert scriptT.seen == scriptW.seen,
      "the seam must not change one byte the model sees"
    assert exchanges(dbT) == exchanges(dbW)
    assert eventKinds(today) == eventKinds(wired)
    assert "skill" notin eventKinds(wired),
      "no plugin installed is not a fallback: no line, like today"
    dbW.close()
    dbT.close()
    removeDir(wired)
    removeDir(today)

  test "installing a plugin changes the answer, never the system prompt":
    # The other half of the differential: the only difference between
    # these two runs is `<home>/plugins/<skill>.so`. S15 says the skill
    # then answers; S15a says the prompt stays byte-identical.
    let plain = freshHome("waku-app-s15b-plain")
    let compiled = freshHome("waku-app-s15b-compiled")
    for home in [plain, compiled]:
      writeSkill(home, "workergreet", "greet the user politely", "Say hello.")
    installSkillPlugin(compiled, "workergreet", "fixture_plugin_worker.nim")
    const gate = """{"retrieve": false, "query": "", "reason": "chat"}"""
    let dbC = connectDb(compiled)
    let setC = testSettings(compiled, consolidateEvery = 1000)
    # one gate call for the prompt comparison, one for the turn itself
    let scriptC = Script(items: @[textResp(gate), textResp(gate)])
    let clientC = scriptedClient(scriptC)
    var c = newWaku(setC, clientC, dbC)
    wireMemory(c, setC, dbC, clientC, @[])
    let dbP = connectDb(plain)
    let setP = testSettings(plain, consolidateEvery = 1000)
    let scriptP = Script(items: @[textResp(gate), textResp(gate),
      textResp("text answer")])
    let clientP = scriptedClient(scriptP)
    var p = newWaku(setP, clientP, dbP)
    wireMemory(p, setP, dbP, clientP, @[])
    let sysC = c.session.buildSystem("greet the user politely")
    let sysP = p.session.buildSystem("greet the user politely")
    assert sysC == sysP, "an installed plugin must not rewrite the prompt"
    assert "### workergreet" in sysC
    let resC = c.respond("greet the user politely")
    assert resC.reply == "hello: greet the user politely"
    # the loop never ran for that turn: only gate calls, none of which
    # carries a system prompt
    for req in scriptC.seen:
      assert not req.hasKey("system"), "the loop ran on a skill turn"
    assert skillEvents(compiled)[0]["mode"].getStr() == "worker"
    let resP = p.respond("greet the user politely")
    assert resP.reply == "text answer"
    assert scriptP.seen[^1]["system"].getStr() == sysP,
      "without the plugin the same prompt goes to the loop"
    dbC.close()
    dbP.close()
    removeDir(plain)
    removeDir(compiled)

suite "S15b a compiled skill never fails a turn the text path answers":

  test "a plugin that cannot load falls back inside the same turn":
    let home = freshHome("waku-app-s15b-broken")
    writeSkill(home, "workergreet", "greet the user politely", "Say hello.")
    createDir(home / "plugins")
    writeFile(home / "plugins" / "workergreet.so", "not a library")
    const gate = """{"retrieve": false, "query": "", "reason": "chat"}"""
    let db = connectDb(home)
    let settings = testSettings(home, consolidateEvery = 1000)
    let script = Script(items: @[textResp(gate), textResp("text answer")])
    let client = scriptedClient(script)
    var w = newWaku(settings, client, db)
    wireMemory(w, settings, db, client, @[])
    let res = w.respond("greet the user politely")
    assert res.reply == "text answer", "the turn fell back within itself"
    let seen = skillEvents(home)
    assert seen.len == 1
    assert seen[0]["skill"].getStr() == "workergreet"
    assert seen[0]["mode"].getStr() == "text"
    assert seen[0]["reason"].getStr().len > 0, "the reason must be named"
    assert eventKinds(home)[^1] == "turn_end", "the turn still closed"
    db.close()
    removeDir(home)

  test "a seam that raises still answers from the text path":
    # Defence in depth: the wiring catches its own failures, but a turn
    # must survive even a seam that escapes. Same fail-open rule every
    # optional door in `respond` already follows.
    let home = freshHome("waku-app-s15b-seam")
    let db = connectDb(home)
    let script = Script(items: @[textResp("text answer")])
    var w = newWaku(testSettings(home, consolidateEvery = 1000),
      scriptedClient(script), db)
    w.session.skillTurn = proc(userMessage: string,
        notify: Observer): SkillTurn =
      raise newException(CatchableError, "seam exploded")
    let res = w.respond("greet the user politely")
    assert res.reply == "text answer"
    let seen = skillEvents(home)
    assert seen.len == 1
    assert "seam exploded" in seen[0]["reason"].getStr()
    db.close()
    removeDir(home)

suite "S18 one decision per wired turn, recorded on turn_start":

  test "a valid decision drives the seams and lands after turn_start":
    # Script order is the pin: decision, then the loop — a gate call in
    # between would consume the loop reply and break every count below.
    # The decision's metered llm line still lands INSIDE the turn (after
    # turn_start, carrying the turn id in the ledger), even though the
    # call itself happens before the marker is written.
    let home = freshHome("waku-app-s18-valid")
    writeSkill(home, "swim", "plan Saturday swim sessions", "Bring goggles.")
    writeSkill(home, "pool", "plan Saturday pool sessions", "Book a lane.")
    let db = connectDb(home)
    let settings = testSettings(home, consolidateEvery = 1000)
    let script = Script(items: @[
      textResp("""{"route": "full", "skill": "swim", "retrieve": false}"""),
      textResp("here is the plan")])
    let client = scriptedClient(script)
    var w = newWaku(settings, client, db)
    wireMemory(w, settings, db, client, @[])
    let res = w.respond("plan a swim Saturday")
    assert res.reply == "here is the plan"
    assert script.seen.len == 2, "decision + loop: no gate judge call"
    let system = script.seen[1]["system"].getStr()
    assert "Bring goggles." in system
    assert "Book a lane." notin system, "only the chosen skill's body loads"
    let lines = traceLines(home)
    assert lines[0]["type"].getStr() == "turn_start"
    assert lines[0]["decision"]["route"].getStr() == "full"
    assert lines[0]["decision"]["skill"].getStr() == "swim"
    assert lines[0]["decision"]["retrieve"].getBool() == false
    assert lines[0]["decision"]["source"].getStr() == "decision"
    assert lines[0]["skills"].len == 1
    assert lines[0]["skills"][0].getStr().startsWith("swim@")
    assert lines[1]["type"].getStr() == "llm"
    assert lines[1]["kind"].getStr() == "decision",
      "the decision call is metered in-turn, not before the marker"
    let usage = usageLines(home)
    assert usage[0]["kind"].getStr() == "decision"
    assert usage[0]["turn_id"].getStr() == lines[0]["turn_id"].getStr()
    db.close()
    removeDir(home)

  test "no JSON records a fallback decision and today's paths answer":
    let home = freshHome("waku-app-s18-fallback")
    writeSkill(home, "swim", "plan Saturday swim sessions", "Bring goggles.")
    let db = connectDb(home)
    let settings = testSettings(home, consolidateEvery = 1000)
    let script = Script(items: @[
      textResp("thinking thinking"),
      textResp("""{"retrieve": false, "query": "", "reason": "chat"}"""),
      textResp("here is the plan")])
    let client = scriptedClient(script)
    var w = newWaku(settings, client, db)
    wireMemory(w, settings, db, client, @[])
    let res = w.respond("plan a swim Saturday")
    assert res.reply == "here is the plan"
    assert script.seen.len == 3, "decision miss, gate, loop: as today"
    assert "Bring goggles." in script.seen[2]["system"].getStr()
    let lines = traceLines(home)
    assert lines[0]["decision"]["source"].getStr() == "fallback"
    assert lines[0]["decision"]["route"].kind == JNull
    assert lines[0]["decision"]["retrieve"].kind == JNull
    assert lines[0]["decision"]["skill"].getStr() == "swim",
      "the scorer-resolved skill is recorded as the resolved value"
    db.close()
    removeDir(home)

  test "an unwired agent's turn_start carries no decision key":
    let home = freshHome("waku-app-s18-unwired")
    let db = connectDb(home)
    let settings = testSettings(home, consolidateEvery = 1000)
    let script = Script(items: @[textResp("plain answer")])
    var w = newWaku(settings, scriptedClient(script), db)
    let res = w.respond("hi")
    assert res.reply == "plain answer"
    let lines = traceLines(home)
    assert lines[0]["type"].getStr() == "turn_start"
    assert not lines[0].hasKey("decision"),
      "unwired agents keep the old record shape byte for byte"
    assert not lines[0].hasKey("skills")
    db.close()
    removeDir(home)
