## Phase 4d tests: triage + gather workflows, binders, brief.
## Offline only: scripted clients, temp homes, no network. Every temp home
## this file creates is gone before the run ends.

import std/algorithm
import std/json
import std/os
import std/strutils
import std/times
import std/unittest

import db_connector/db_sqlite

import ../src/app
import ../src/brief
import ../src/db
import ../src/delegate
import ../src/gather
import ../src/graph/engine
import ../src/loop
import ../src/memory
import ../src/observability
import ../src/observe
import ../src/session
import ../src/trace
import ../src/triage
import ../src/wire
import ../src/worker_gather

type
  Script = ref object
    items: seq[JsonNode]
    pos: int
    seen: seq[JsonNode]

  Recorder = ref object
    events: seq[JsonNode]

proc textResp(text: string): JsonNode =
  %*{"stop_reason": "end_turn", "usage": {"in": 1, "out": 1},
     "content": [{"type": "text", "text": text}]}

proc scriptedClient(script: Script): LlmClient =
  LlmClient(create: proc(req: JsonNode): JsonNode =
    script.seen.add(copy(req))
    result = script.items[script.pos]
    inc script.pos)

proc observe(r: Recorder): Observer =
  result = proc(kind: string, ev: JsonNode) =
    var e = copy(ev)
    e["kind"] = %kind
    r.events.add(e)

## `freshHome` records each home it makes here. Two tests once forgot to
## remove theirs, so every run of this suite left a `waku-tri-*` dir in /tmp
## for good. The last suite in this file fails when a run leaves one behind.
var tempHomes: seq[string] = @[]

proc freshHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)
  tempHomes.add(result)

proc wakuTempDirs(): seq[string] =
  ## Every `/tmp` dir whose name starts with `waku-`, sorted. A dir this
  ## suite made must not show up after the run, and the dirs another suite
  ## made sit in both the before and the after listing, so they cancel out.
  for kind, path in walkDir(getTempDir()):
    if kind == pcDir and extractFilename(path).startsWith("waku-"):
      result.add(extractFilename(path))
  result.sort()

proc removeTempHomes() =
  ## The run's teardown: it removes every home `freshHome` made, and it is
  ## the only code in this file that does. `removeDir` does not fail on a dir
  ## that is already gone, so a test that cleaned up early costs nothing.
  for home in tempHomes:
    removeDir(home)
  tempHomes.setLen(0)

## What /tmp held before this run touched it: the pin compares against this.
let wakuTempDirsAtStart = wakuTempDirs()

proc testSettings(home: string): Settings =
  Settings(provider: "openai", apiKey: "", model: "m", home: home,
           smallModel: "mini", maxIterations: 10, maxTokens: 8192,
           historyTurns: 12)

proc fullStub(reply: string): FullFn =
  result = proc(s: JsonNode, n: Observer): LoopResult =
    LoopResult(reply: reply, toolCalls: @[], iterations: 2)

suite "phase 4d classify":
  test "the classify call is metered as triage":
    let script = Script(items: @[textResp("{\"route\": \"quick\"}")],
      seen: @[])
    var llms: seq[JsonNode] = @[]
    let obs: Observer = proc(kind: string, ev: JsonNode) =
      if kind == "llm":
        llms.add(ev)
    let (route, _) = classifyMessage(scriptedClient(script), "mini",
      "hi", obs)
    assert route == "quick"
    assert llms.len == 1
    assert llms[0]["kind"].getStr() == "triage"
    assert llms[0]["model"].getStr() == "mini"
    assert llms[0]["usage"]["in"].getInt() == 1
  test "no JSON fails open to full":
    let script = Script(items: @[textResp("just answer it")])
    assert classifyMessage(scriptedClient(script), "mini", "hi") ==
      (route: "full", reason: "no JSON — failing open")

  test "a bad route fails open and says which":
    let script = Script(items: @[textResp("{\"route\": \"sideways\"}")])
    let (route, reason) = classifyMessage(scriptedClient(script), "m", "hi")
    assert route == "full"
    assert "sideways" in reason

  test "JSON is sliced out of surrounding noise":
    let script = Script(items: @[textResp("sure: {\"route\": \"quick\", " &
      "\"reason\": \"thanks\"} done")])
    assert classifyMessage(scriptedClient(script), "mini", "thanks!") ==
      (route: "quick", reason: "thanks")

  test "a broken client fails open with the error name":
    let bad = LlmClient(create: proc(req: JsonNode): JsonNode =
      raise newException(ValueError, "down"))
    let (route, reason) = classifyMessage(bad, "mini", "hi")
    assert route == "full"
    assert "ValueError" in reason

  test "a refusal carries the provider message, repeats marked once":
    let bad = LlmClient(create: proc(req: JsonNode): JsonNode =
      raise newException(LlmRefused, "reasoning model cannot comply"))
    let (route1, reason1) = classifyMessage(bad, "mini", "hi")
    assert route1 == "full"
    assert "reasoning model cannot comply" in reason1
    assert "(repeats)" notin reason1
    let (route2, reason2) = classifyMessage(bad, "mini", "hi again")
    assert route2 == "full"
    assert "(repeats)" in reason2

  test "a truncated brace never crashes, it fails open":
    # prosa + `{` cortada por max_tokens: rfind('}') == -1 would slice
    # text[a .. -1] and raise RangeDefect (a Defect, uncatchable by the
    # fail-open layers) — the guard turns it into plain "no JSON"
    let script = Script(items: @[textResp("thinking… {\"route\": ")])
    assert classifyMessage(scriptedClient(script), "mini", "hi") ==
      (route: "full", reason: "no JSON — failing open")

  test "identical no-JSON failures mark repeats":
    resetTriageFailState()
    let script = Script(items: @[textResp("thinking"), textResp("thinking")])
    let (route1, reason1) = classifyMessage(scriptedClient(script), "mini", "hi")
    let (route2, reason2) = classifyMessage(scriptedClient(script), "mini", "hi again")
    assert (route1, reason1) == ("full", "no JSON — failing open")
    assert "(repeats)" notin reason1
    assert reason2 == "no JSON — failing open (repeats)"
    assert route2 == "full"
    resetTriageFailState()

  test "the rendered prompt keeps single braces and fills the message":
    let script = Script(items: @[textResp("{\"route\": \"full\"}")])
    discard classifyMessage(scriptedClient(script), "mini", "hello")
    let prompt = script.seen[0]["messages"][0]["content"].getStr()
    assert "{\"route\": \"quick\" or \"full\"" in prompt
    assert "User message: hello" in prompt

suite "phase 4d calendar":
  test "missing ics reads (no calendar)":
    # no removeDir here: freshHome recorded this home, the run removes it
    assert todaysEvents(freshHome("waku-tri-nocal")) == "(no calendar)"

  test "only today's events are listed":
    let home = freshHome("waku-tri-ics")
    let today = format(now(), "yyyyMMdd")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:Old thing\nDTSTART:20000101T100000\n" &
      "BEGIN:VEVENT\nSUMMARY:Swim\nDTSTART:" & today & "T090000\n")
    assert todaysEvents(home) == "Swim"

  test "an escaped SUMMARY displays unescaped (INJEXT writer symmetry)":
    let home = freshHome("waku-tri-ics-esc")
    let today = format(now(), "yyyyMMdd")
    # Exactly what slice 2's ICS writer emits for the title
    # "Meet, Inc; Q3\plan<LF>review" (RFC 5545 TEXT escapes):
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:Meet\\, Inc\\; Q3\\\\plan\\nreview\n" &
      "DTSTART:" & today & "T090000\n")
    assert todaysEvents(home) == "Meet, Inc; Q3\\plan\nreview"

  test "a day with nothing reads (nothing today)":
    let home = freshHome("waku-tri-empty")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:Old\nDTSTART:20000101T100000\n")
    assert todaysEvents(home) == "(nothing today)"

suite "phase 4d triage graph":
  test "topology has the five nodes and the join":
    let d = triageTopology()
    assert d["nodes"].len == 5
    var names: seq[string] = @[]
    for n in d["nodes"]: names.add(n["name"].getStr())
    assert names == @["classify", "check_calendar", "quick_reply",
                     "full_agent", "gather"]

  test "quick path stores the reply and traces triage":
    let g = buildTriageGraph(
      classifyFn = proc(m: string): tuple[route, reason: string] =
        ("quick", "trivial"),
      calendarFn = proc(): string = "(nothing today)",
      quickFn = proc(s: JsonNode): string = "hi!",
      fullFn = proc(s: JsonNode, n: Observer): LoopResult =
        raise newException(ValueError, "must not run"))
    var state = %*{"message": "thanks"}
    let rec = Recorder()
    discard runGraph(g, state, rec.observe())
    assert state["reply"].getStr() == "hi!"
    assert state["calendar"].getStr() == "(nothing today)"
    var sawTriage = false
    for e in rec.events:
      if e["kind"].getStr() == "triage":
        sawTriage = true
        assert e["route"].getStr() == "quick"
        assert e["reason"].getStr() == "trivial"
    assert sawTriage

  test "full path serializes the turn under result":
    let g = buildTriageGraph(
      classifyFn = proc(m: string): tuple[route, reason: string] =
        ("full", "needs tools"),
      calendarFn = proc(): string = "",
      quickFn = proc(s: JsonNode): string = raise
        newException(ValueError, "must not run"),
      fullFn = fullStub("did it"))
    var state = %*{"message": "schedule x"}
    discard runGraph(g, state)
    assert state["result"]["reply"].getStr() == "did it"
    assert state["result"]["iterations"].getInt() == 2

suite "phase 4d triage binder":
  test "a failed quick_reply answers nothing, the loop takes over":
    var calls = 0
    let client = LlmClient(create: proc(req: JsonNode): JsonNode =
      inc calls
      if calls == 1:
        return textResp("{\"route\": \"quick\"}")
      raise newException(ValueError, "quick down"))
    let turn = triageGraphTurn(client, "mini",
      freshHome("waku-tri-noreply"),
      proc(st: JsonNode, n: Observer, s: bool): LoopResult =
        raise newException(ValueError, "must not run"))
    # quick_reply's call raises -> node error drains -> no reply, no result
    let (answered, res) = turn("thanks", nil, false)
    assert answered == false
    assert res.reply == ""

  test "quick triage answers small and cards it":
    let home = freshHome("waku-tri-bindq")
    let db = connectDb(home)
    let script = Script(items: @[textResp("{\"route\": \"quick\", " &
      "\"reason\": \"thanks\"}"), textResp("you're welcome!")])
    var w = newWaku(testSettings(home),
                    scriptedClient(script), db)
    w.graphTurn = triageGraphTurn(scriptedClient(script), "mini", home,
      proc(st: JsonNode, n: Observer, s: bool): LoopResult =
        w.runFullTurn(st.jget("message").getStr(), n, s))
    assert w.respond("thanks").reply == "you're welcome!"
    assert script.seen.len == 2  # classify + quick reply, no loop turn
    assert script.seen[1]["model"].getStr() == "mini"
    let rows = db.getAllRows(
      sql"SELECT meta FROM chat_log WHERE role='assistant'")
    let meta = parseJson(rows[0][0])
    assert meta["model"].getStr() == "mini"
    assert meta["graph"]["route"].getStr() == "quick"
    db.close()

  test "full triage runs the same loop as the plain door":
    let home = freshHome("waku-tri-bindf")
    let db = connectDb(home)
    let script = Script(items: @[textResp("{\"route\": \"full\"}"),
                                 textResp("scheduled")])
    var w = newWaku(testSettings(home),
                    scriptedClient(script), db)
    w.graphTurn = triageGraphTurn(scriptedClient(script), "mini", home,
      proc(st: JsonNode, n: Observer, s: bool): LoopResult =
        w.runFullTurn(st.jget("message").getStr(), n, s))
    assert w.respond("schedule swim").reply == "scheduled"
    let rows = db.getAllRows(
      sql"SELECT meta FROM chat_log WHERE role='assistant'")
    let meta = parseJson(rows[0][0])
    assert meta["model"].getStr() == "m"
    assert meta["graph"]["route"].getStr() == "full"
    db.close()

suite "S18 triage consumes the decision":

  proc nodeStarts(rec: Recorder): seq[string] =
    for e in rec.events:
      if e["kind"].getStr() == "node_start":
        result.add(e["node"].getStr())

  test "the decision gate jumps past classify when the route is decided":
    var classifyCalls = 0
    let g = buildTriageGraph(
      classifyFn = proc(m: string): tuple[route, reason: string] =
        inc classifyCalls
        ("full", "must not be asked"),
      calendarFn = proc(): string = "(nothing today)",
      quickFn = proc(s: JsonNode): string = "hi!",
      fullFn = proc(s: JsonNode, n: Observer): LoopResult =
        raise newException(ValueError, "must not run"),
      withDecisionGate = true)
    var state = %*{"message": "thanks", "decision_route": "quick"}
    let rec = Recorder()
    discard runGraph(g, state, rec.observe())
    assert classifyCalls == 0, "classify made no call of its own"
    assert state["reply"].getStr() == "hi!"
    let visited = nodeStarts(rec)
    assert "decision_gate" in visited
    assert "classify" notin visited, "the jump skipped classify entirely"
    var sawDecided = false
    for e in rec.events:
      if e["kind"].getStr() == "triage":
        sawDecided = true
        assert e["route"].getStr() == "quick"
        assert e["reason"].getStr() == "decision"
    assert sawDecided, "the gate still announces the triage event"

  test "with no decided route the gate falls through to classify":
    var classifyCalls = 0
    let g = buildTriageGraph(
      classifyFn = proc(m: string): tuple[route, reason: string] =
        inc classifyCalls
        ("full", "needs tools"),
      calendarFn = proc(): string = "",
      quickFn = proc(s: JsonNode): string = raise
        newException(ValueError, "must not run"),
      fullFn = fullStub("did it"),
      withDecisionGate = true)
    var state = %*{"message": "schedule x"}
    let rec = Recorder()
    discard runGraph(g, state, rec.observe())
    assert classifyCalls == 1
    assert state["result"]["reply"].getStr() == "did it"
    let visited = nodeStarts(rec)
    assert "decision_gate" in visited and "classify" in visited

  test "the binder routes from the decision with zero classify calls":
    let script = Script(items: @[textResp("quick hi!")])
    let turn = triageGraphTurn(scriptedClient(script), "mini",
      freshHome("waku-s18-bindquick"),
      proc(st: JsonNode, n: Observer, s: bool): LoopResult =
        raise newException(ValueError, "must not run"),
      decisionFor = proc(m: string): TurnDecision =
        TurnDecision(hasDecision: true, routeResolved: true, route: "quick",
          skillResolved: true, retrieveResolved: true, retrieve: false))
    let (answered, res) = turn("thanks", nil, false)
    assert answered and res.reply == "quick hi!"
    assert script.seen.len == 1,
      "only the quick reply called the model: classify stayed silent"

  test "the binder falls through to classify when the route did not resolve":
    let script = Script(items: @[textResp("{\"route\": \"quick\"}"),
      textResp("hi again")])
    let turn = triageGraphTurn(scriptedClient(script), "mini",
      freshHome("waku-s18-bindfall"),
      proc(st: JsonNode, n: Observer, s: bool): LoopResult =
        raise newException(ValueError, "must not run"),
      decisionFor = proc(m: string): TurnDecision = TurnDecision())
    let (answered, res) = turn("thanks", nil, false)
    assert answered and res.reply == "hi again"
    assert script.seen.len == 2, "classify ran, then the quick reply"

suite "phase 4d gather workflow":
  test "the router reads counts, never prose":
    assert needsAction(%*{"gh_open_prs": 0, "gh_open_issues": 0,
                          "cal_event_count": 0}) == "quiet"
    assert needsAction(%*{"gh_open_prs": 1, "gh_open_issues": 0,
                          "cal_event_count": 0}) == "propose"
    assert needsAction(%*{"gh_open_prs": 0, "gh_open_issues": 0,
                          "cal_event_count": 2}) == "propose"
    assert needsAction(%*{"gh_open_prs": 0, "gh_open_issues": 0,
                          "cal_event_count": 0,
                          "gl_mr_open": 1}) == "propose"
    assert needsAction(%*{"gh_open_prs": 0, "gh_open_issues": 0,
                          "cal_event_count": 0,
                          "gl_issue_open": 2}) == "propose"

  test "every scan owns its key prefix":
    assert scanKeys("scan_github") ==
      @["gh_text", "gh_open_prs", "gh_open_issues"]
    assert scanKeys("scan_gitlab") ==
      @["gl_text", "gl_mr_open", "gl_issue_open"]
    assert scanKeys("scan_web") == @["web_text"]
    assert scanKeys("scan_calendar") == @["cal_text", "cal_event_count"]
    assert scanKeys("scan_memory") == @["mem_text"]
    assert scanKeys("nope") == @[]

  test "safeScan turns failure into honest text":
    let outp = safeScan(%*{"web_text": ""}, proc(): JsonNode =
      raise newException(ValueError, "boom"))
    assert outp["web_text"].getStr() == "unavailable (ValueError: boom)"

  test "quiet runs draft nothing":
    let g = buildGatherGraph(
      githubFn = proc(): JsonNode =
        %*{"gh_text": "", "gh_open_prs": 0, "gh_open_issues": 0},
      webFn = proc(): string = "",
      calendarFn = proc(): JsonNode =
        %*{"cal_text": "", "cal_event_count": 0},
      memoryFn = proc(): string = "",
      synthFn = proc(s: JsonNode): string = "empty",
      draftFn = proc(s: JsonNode): string = raise
        newException(ValueError, "must not run"))
    var state = newJObject()
    discard runGraph(g, state)
    assert state["digest"].getStr() == "empty"
    assert not state.hasKey("draft_path")

  test "propose runs the draft":
    let g = buildGatherGraph(
      githubFn = proc(): JsonNode =
        %*{"gh_text": "one PR", "gh_open_prs": 1, "gh_open_issues": 0},
      webFn = proc(): string = "",
      calendarFn = proc(): JsonNode =
        %*{"cal_text": "", "cal_event_count": 0},
      memoryFn = proc(): string = "",
      synthFn = proc(s: JsonNode): string = "brief!",
      draftFn = proc(s: JsonNode): string = "/tmp/x.md")
    var state = newJObject()
    discard runGraph(g, state)
    assert state["draft_path"].getStr() == "/tmp/x.md"

  test "topology has seven nodes and no agent among them":
    let d = gatherTopology()
    assert d["nodes"].len == 7
    for n in d["nodes"]:
      assert n["kind"].getStr() != "agent"  # rule 1: propose, never act

suite "phase 4d gather binders":
  test "calendar binder counts semicolon-separated titles":
    let home = freshHome("waku-g-cal")
    assert calendarBinder(home)() ==
      %*{"cal_text": "(no calendar)", "cal_event_count": 0}
    let today = format(now(), "yyyyMMdd")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:A\nDTSTART:" & today & "T090000\n" &
      "BEGIN:VEVENT\nSUMMARY:B\nDTSTART:" & today & "T100000\n")
    assert calendarBinder(home)() ==
      %*{"cal_text": "A; B", "cal_event_count": 2}

  test "memory binder reads facts, honestly empty when none":
    let home = freshHome("waku-g-mem")
    let db = connectDb(home)
    assert memoryBinder(home)() == "(nothing relevant)"
    db.addFact("release", "project repo contributors plan")
    let found = memoryBinder(home)()
    assert "[release]" in found
    db.close()

  test "draft binder writes inside the outbox":
    let home = freshHome("waku-g-draft")
    let path = draftBinder(home)(%*{"digest": "# Morning"})
    assert path == home / "outbox" /
      ("gather-" & format(now(), "yyyy-MM-dd") & ".md")
    assert readFile(path) == "# Morning\n"

  test "a headless gather keeps the digest and writes nothing":
    # Slice 9: a worker may not write runtime data. No `state.db` (the
    # memory scan holds no store), no trace (the tracer is silenced), no
    # outbox draft (`writeDraft = false`) — the orchestrator owns them.
    let home = getTempDir() / ("waku-g-headless-" & $getCurrentProcessId())
    if dirExists(home):
      removeDir(home)
    createDir(home)
    tempHomes.add(home)
    let today = format(now(), "yyyyMMdd")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:A\nDTSTART:" & today & "T090000\n")
    let script = Script(items: @[textResp("One meeting.")])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    let state = runGather(w, writeDraft = false)
    assert state["digest"].getStr() == "One meeting."
    assert state["cal_event_count"].getInt() == 1
    assert state["draft_path"].getStr() == ""
    assert "no local store" in state["mem_text"].getStr()
    var left: seq[string] = @[]
    for kind, path in walkDir(home):
      left.add(extractFilename(path))
    assert left == @["calendar.ics"]

  test "slice 10: a headless gather keeps its synth usage in the state":
    # The worker cannot write the ledger (silent tracer, no runtime
    # data), so `runGather` hands the synth call's usage back inside
    # the state: `runGatherWorker` turns it into the `cost` child line
    # the orchestrator records. Same usage the response carried.
    let home = getTempDir() / ("waku-g-usage-" & $getCurrentProcessId())
    if dirExists(home):
      removeDir(home)
    createDir(home)
    tempHomes.add(home)
    let today = format(now(), "yyyyMMdd")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:A\nDTSTART:" & today & "T090000\n")
    let usageResp = %*{"stop_reason": "end_turn",
      "usage": {"in": 7, "out": 3},
      "content": [{"type": "text", "text": "One meeting."}]}
    let script = Script(items: @[usageResp])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    let state = runGather(w, writeDraft = false)
    assert state["usage"]["in"].getInt() == 7
    assert state["usage"]["out"].getInt() == 3
    assert state["usage"]["model"].getStr() == "m"
    assert state["usage"]["kind"].getStr() == "gather"

  test "drafting and headless gathers answer the same digest":
    let filedHome = freshHome("waku-g-draft-filed")
    let headlessHome = freshHome("waku-g-draft-headless")
    let today = format(now(), "yyyyMMdd")
    let stamp = format(now(), "yyyy-MM-dd")
    for home in [filedHome, headlessHome]:
      writeFile(home / "calendar.ics",
        "BEGIN:VEVENT\nSUMMARY:A\nDTSTART:" & today & "T090000\n")
    let filedScript = Script(items: @[textResp("One meeting.")])
    let db = connectDb(filedHome)
    var filed = newWaku(testSettings(filedHome), scriptedClient(filedScript), db)
    let filedState = runGather(filed)
    db.close()
    let headlessScript = Script(items: @[textResp("One meeting.")])
    var headless = newWaku(testSettings(headlessHome),
      scriptedClient(headlessScript))
    headless.tracer.silent = true
    let headlessState = runGather(headless, writeDraft = false)
    assert filedState["digest"].getStr() == headlessState["digest"].getStr()
    assert filedState["draft_path"].getStr() ==
      filedHome / "outbox" / ("gather-" & stamp & ".md")
    assert headlessState["draft_path"].getStr() == ""
    assert not dirExists(headlessHome / "outbox")

  test "bound gather runs end to end and stays quiet":
    let home = freshHome("waku-g-e2e")
    let db = connectDb(home)
    let script = Script(items: @[textResp("All quiet.")])
    var w = newWaku(testSettings(home), scriptedClient(script), db)
    let state = runGather(w)
    assert state["digest"].getStr() == "All quiet."
    assert not state.hasKey("draft_path")  # stubs: no counts, no draft
    assert state["errors"].len == 0
    # the synth prompt saw every section, even empty ones
    assert "WHAT THE WEB SAYS:" in script.seen[0]["messages"][0]["content"].getStr()
    db.close()

suite "phase 4d brief":
  test "runBrief responds and files the reply":
    let home = freshHome("waku-brief")
    let db = connectDb(home)
    let script = Script(items: @[textResp("Your week: swim.")])
    var w = newWaku(testSettings(home), scriptedClient(script), db)
    let (reply, path) = runBrief(w)
    assert reply == "Your week: swim."
    assert path == home / "outbox" /
      ("brief-" & format(now(), "yyyy-MM-dd") & ".txt")
    assert readFile(path) == "Your week: swim.\n"
    db.close()

## T19 (S1,S2): the worker runs on the model the child line names.
## The override governs the one call it was meant for — the gather
## synthesis — so the `cost` line the worker emits names the model the
## ledger prices, while the app's own settings stay the parent's.

suite "T19 worker model override":

  proc ledgerRows(path: string): seq[JsonNode] =
    for line in readFile(path).strip().splitLines():
      if line.strip().len > 0:
        result.add(parseJson(line))

  proc traceRows(path: string): seq[JsonNode] =
    for line in readFile(path).strip().splitLines():
      if line.strip().len > 0:
        result.add(parseJson(line))

  test "the synth call names the override and the state reports it back":
    let home = freshHome("waku-g-model")
    let usageResp = %*{"stop_reason": "end_turn",
      "usage": {"in": 7, "out": 3},
      "content": [{"type": "text", "text": "One meeting."}]}
    let script = Script(items: @[usageResp])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    let state = runGather(w, writeDraft = false, model = "worker-model")
    assert script.seen.len == 1
    assert script.seen[0]["model"].getStr() == "worker-model"
    assert state["usage"]["model"].getStr() == "worker-model"
    assert state["usage"]["in"].getInt() == 7
    assert state["digest"].getStr() == "One meeting."
    # the override never rewrites the app: it governs one call, nothing else
    assert w.settings.model == "m"

  test "no override asks for the app's own model":
    let home = freshHome("waku-g-model-inherit")
    let script = Script(items: @[textResp("One meeting.")])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    discard runGather(w, writeDraft = false)
    assert script.seen.len == 1
    assert script.seen[0]["model"].getStr() == "m"

  test "one delegated cost row, named and priced by the override":
    # The whole chain, with real parts and no fake: the gather runs on
    # the task line's model (the same expression `runWorkerCmd` uses),
    # the worker emits that model on its `cost` line, and the parent's
    # existing single mapping books ONE row — priced with the override,
    # never with the parent's model and never twice.
    let home = freshHome("waku-g-model-ledger")
    let usageResp = %*{"stop_reason": "end_turn",
      "usage": {"in": 7, "out": 3},
      "content": [{"type": "text", "text": "One meeting."}]}
    let script = Script(items: @[usageResp])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    let taskLine = delegateTaskLine("t_1", "t_2", "morning briefing", "",
      30000, 8, model = "worker-model")
    let raw = $taskLine
    let lines = runGatherWorker(taskLine,
      proc(): JsonNode = runGather(w, writeDraft = false,
        model = taskLineModel(raw)))
    var t = newTracer(home, "openai", "m")
    t.turn("hi")
    for pair in delegateTracePairs(lines):
      t.event(pair.kind, pair.ev)
    t.endTurn("yo", 1)
    let rows = ledgerRows(home / "usage.jsonl")
    assert rows.len == 1, "one delegated call, one ledger row (L27)"
    assert rows[0]["model"].getStr() == "worker-model"
    assert rows[0]["kind"].getStr() == "gather"
    assert rows[0]["in"].getInt() == 7
    assert rows[0]["out"].getInt() == 3
    var costRow: JsonNode = nil
    for row in traceRows(t.path):
      if row["type"].getStr() == "cost":
        costRow = row
    assert not costRow.isNil
    assert costRow["model"].getStr() == "worker-model"
    assert costRow["cost_usd"].getFloat() ==
      llmCost("openai", "worker-model", %*{"in": 7, "out": 3})
    # the same read the dashboard and `/api/observability` use
    let agents = agentsSummary(traceRows(t.path))
    assert agents.len == 1
    assert agents[0]["agent"].getStr() == "gather"
    assert agents[0]["cost"].getFloat() ==
      llmCost("openai", "worker-model", %*{"in": 7, "out": 3})

## The run's teardown, between the last suite that makes a home and the one
## that checks. It sits at module level so a --filter that skips suites still
## cleans up.
removeTempHomes()

suite "phase 4d temp homes":
  test "the run leaves no /tmp waku dir behind":
    check wakuTempDirs() == wakuTempDirsAtStart

  test "T21-D: a headless gather uses the task snapshot without a store":
    let home = getTempDir() / ("waku-g-ctx-" & $getCurrentProcessId())
    if dirExists(home):
      removeDir(home)
    createDir(home)
    tempHomes.add(home)
    let today = format(now(), "yyyyMMdd")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:A\nDTSTART:" & today & "T090000\n")
    let script = Script(items: @[textResp("One meeting.")])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    let state = runGather(w, writeDraft = false, memoryText = "remember the launch")
    assert state["mem_text"].getStr() == "remember the launch"
    assert state["digest"].getStr() == "One meeting."
    assert state["draft_path"].getStr() == ""
    var left: seq[string] = @[]
    for kind, path in walkDir(home):
      left.add(extractFilename(path))
    assert left == @["calendar.ics"]

  test "T21-D: empty snapshot keeps the unavailable text":
    let home = getTempDir() / ("waku-g-ctx-empty-" & $getCurrentProcessId())
    if dirExists(home):
      removeDir(home)
    createDir(home)
    tempHomes.add(home)
    let today = format(now(), "yyyyMMdd")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:A\nDTSTART:" & today & "T090000\n")
    let script = Script(items: @[textResp("One meeting.")])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    let state = runGather(w, writeDraft = false, memoryText = "   ")
    assert "no local store" in state["mem_text"].getStr()

suite "T3 headless brief":

  test "a headless brief answers without filing anything":
    # Slice-9 rules for the second worker: no outbox copy, no store —
    # the orchestrator owns every write of the turn.
    let home = freshHome("waku-g-brief-headless")
    let today = format(now(), "yyyyMMdd")
    writeFile(home / "calendar.ics",
      "BEGIN:VEVENT\nSUMMARY:A\nDTSTART:" & today & "T090000\n")
    let script = Script(items: @[textResp("Week ahead.")], seen: @[])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    let reply = runBriefHeadless(w)
    assert reply == "Week ahead."
    # No turn data: no outbox copy, no store, no traces. `SOUL.md` may
    # exist — the loop creates the persona file on first run for every
    # command, worker or not; that is setup, not a write of this turn.
    assert not dirExists(home / "outbox")
    assert not fileExists(home / "state.db")
    assert not dirExists(home / "traces")
    assert not fileExists(home / "outbox" / "brief-test.md")

  test "the model override wins for the turn only":
    let home = freshHome("waku-g-brief-model")
    let script = Script(items: @[textResp("Week ahead."),
                                 textResp("Week ahead.")], seen: @[])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    assert w.settings.model == "m"
    discard runBriefHeadless(w, model = "worker-model")
    assert w.settings.model == "worker-model"
    var plain = newWaku(testSettings(home), scriptedClient(script))
    discard runBriefHeadless(plain)
    assert plain.settings.model == "m"

  test "the snapshot reaches the model request as retrieved memory":
    let home = freshHome("waku-g-brief-ctx")
    let script = Script(items: @[textResp("Week ahead.")], seen: @[])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    discard runBriefHeadless(w, memoryText = "remember the launch")
    assert script.seen.len == 1
    assert "remember the launch" in $script.seen[0]
    assert "Relevant memory" in $script.seen[0]

  test "an empty snapshot keeps the wired retrieve untouched":
    let home = freshHome("waku-g-brief-ctx-empty")
    let script = Script(items: @[textResp("Week ahead.")], seen: @[])
    var w = newWaku(testSettings(home), scriptedClient(script))
    w.tracer.silent = true
    w.session.retrieve = proc(msg: string, n: Observer): string = "wired"
    discard runBriefHeadless(w)
    assert w.session.retrieve("anything", nil) == "wired"
