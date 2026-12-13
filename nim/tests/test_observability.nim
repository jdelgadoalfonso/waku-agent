## Observability page — turns, tools, memory, spend and evals.
##
## Offline only: temp homes with crafted traces, no model, no sockets.

import std/json
import std/os
import std/strutils
import std/times
import std/unittest

import ../src/observability
import ../src/observe

proc freshHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result / "traces")

proc writeTrace(home, name: string, lines: seq[string]) =
  writeFile(home / "traces" / name, lines.join("\n") & "\n")

proc ev(kind, turn: string): JsonNode =
  %*{"type": kind, "turn_id": turn, "ts": "2026-10-05T10:00:00.000+00:00"}

suite "read events":
  test "files oldest first, bad lines skipped, names listed":
    let home = freshHome("obs-read")
    writeTrace(home, "b.jsonl", @[$(ev("turn_start", "t_1"))])
    writeTrace(home, "a.jsonl", @["not json", $(ev("turn_end", "t_0"))])
    let (events, errors, files) = readEvents(home)
    assert files == @["a.jsonl", "b.jsonl"]
    assert events.len == 2
    assert events[0]["type"].getStr() == "turn_end"
    assert errors.len == 0
    removeDir(home)

  test "a missing traces dir reads empty":
    let (events, errors, files) = readEvents(getTempDir() / "obs-nope-xyz")
    assert events.len == 0 and errors.len == 0 and files.len == 0

  test "unchanged trace files are served from cache until they change":
    # B7: the dashboard poll re-read every trace file every cycle. A
    # same-size, same-stamp rewrite must read back the cached events;
    # an append (size+stamp change) must invalidate that file.
    let home = freshHome("obs-cache")
    writeTrace(home, "a.jsonl", @[$(ev("turn_start", "t_1"))])
    let path = home / "traces" / "a.jsonl"
    # Normalize the stamp to the setter's precision first, so the
    # same-stamp rewrite below yields the identical signature.
    setLastModificationTime(path, getFileInfo(path).lastWriteTime)
    let stamp = getFileInfo(path).lastWriteTime
    let (first, _, _) = readEvents(home)
    assert first.len == 1 and first[0]["turn_id"].getStr() == "t_1"
    writeTrace(home, "a.jsonl", @[$(ev("turn_start", "t_9"))])
    setLastModificationTime(path, stamp)
    let (second, _, _) = readEvents(home)
    assert second.len == 1 and second[0]["turn_id"].getStr() == "t_1"
    writeTrace(home, "a.jsonl", @[$(ev("turn_start", "t_9")),
      $(ev("turn_end", "t_9"))])
    let (third, _, _) = readEvents(home)
    assert third.len == 2 and third[1]["turn_id"].getStr() == "t_9"
    removeDir(home)

suite "group turns":
  test "starts pair with ends, strays and text drop out":
    let events = @[
      %*{"type": "turn_end", "turn_id": "t_0"},
      %*{"type": "turn_start", "turn_id": "t_1",
          "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi"},
      %*{"type": "text", "turn_id": "t_1", "delta": "x"},
      %*{"type": "llm", "turn_id": "t_1"},
      %*{"type": "turn_end", "turn_id": "t_1",
          "ts": "2026-10-05T10:00:01.000+00:00", "reply": "yo",
          "iterations": 2},
      %*{"type": "turn_start", "turn_id": "t_2", "user_message": "open"}]
    let turns = groupTurns(events)
    assert turns.len == 2
    assert turns[0]["turn_id"].getStr() == "t_1"
    assert turns[0]["events"].len == 1
    assert turns[0]["reply"].getStr() == "yo"
    assert turns[0]["iterations"].getInt() == 2
    assert turns[1]["turn_id"].getStr() == "t_2"
    assert turns[1]["unfinished"].getBool()

  test "a start before spec 011 splits the same way":
    let events = @[
      %*{"type": "turn_start", "user_message": "old"},
      %*{"type": "llm"},
      %*{"type": "turn_end", "reply": "done"}]
    let turns = groupTurns(events)
    assert turns.len == 1
    assert turns[0]["turn_id"].getStr() == ""
    assert turns[0]["events"].len == 1

  test "session_id is copied from turn_start, empty when absent":
    # waterfall-chat-reverse T2: groupTurns reads turn fields only
    # from turn_start, so the session id threads through there.
    let events = @[
      %*{"type": "turn_start", "turn_id": "t_1", "session_id": "s-1",
          "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi"},
      %*{"type": "llm", "turn_id": "t_1"},
      %*{"type": "turn_end", "turn_id": "t_1",
          "ts": "2026-10-05T10:00:01.000+00:00", "reply": "yo",
          "iterations": 1},
      %*{"type": "turn_start", "turn_id": "t_2",
          "ts": "2026-10-05T10:00:02.000+00:00", "user_message": "old"},
      %*{"type": "turn_end", "turn_id": "t_2",
          "ts": "2026-10-05T10:00:03.000+00:00", "reply": "done",
          "iterations": 1}]
    let turns = groupTurns(events)
    assert turns.len == 2
    assert turns[0].hasKey("session_id")
    assert turns[0]["session_id"].getStr() == "s-1"
    assert turns[1].hasKey("session_id")
    assert turns[1]["session_id"].getStr() == "",
      "an old trace without the key groups with an empty id"

suite "windows":
  test "today, 7d and all, garbage falls back at the route":
    proc tsOf(ms: int64): string =
      format(fromUnix(ms div 1000).utc,
        "yyyy-MM-dd'T'HH:mm:ss'.''000''+00:00'")
    assert validWindow("today") == "today"
    assert validWindow("7d") == "7d"
    assert validWindow("all") == "all"
    assert validWindow("garbage") == "7d"
    let (okN, nowMs) = parseTsMs("2026-10-05T12:00:00.000+00:00")
    assert okN
    let mid = localMidnightMs(nowMs)
    assert inWindow(tsOf(mid), "today", nowMs)
    assert inWindow(tsOf(mid + 3600 * 1000), "today", nowMs)
    assert not inWindow(tsOf(mid - 1), "today", nowMs),
      "a millisecond before local midnight is yesterday"
    assert inWindow("2026-10-05T12:00:00.000+00:00", "7d", nowMs)
    assert not inWindow(tsOf(nowMs - 8 * 86400 * 1000), "7d", nowMs)
    assert inWindow("2020-01-01T00:00:00.000+00:00", "all", nowMs)
    assert not inWindow("not-a-ts", "7d", nowMs)

proc stepEv(kind: string): JsonNode =
  %*{"type": kind, "ts": "2026-10-05T10:00:00.000+00:00"}

suite "waterfall rows":
  test "each kind draws, graph bookkeeping does not":
    assert stepRow(%*{"type": "gate", "decision": "retrieve",
      "reason": "x"})["kind"].getStr() == "gate"
    let llm = stepRow(%*{"type": "llm", "usage": {"in": 10, "out": 2},
      "stop_reason": "end_turn"})
    assert llm["kind"].getStr() == "llm"
    assert llm["call"].getStr() == "loop"
    assert llm["in"].getInt() == 10
    assert llm["final_answer"].getBool() == false
    let tool = stepRow(%*{"type": "tool", "tool": "echo",
      "args": %*{"x": 1}, "output": "hi",
      "call_id": "t1", "duration_ms": 4})
    assert tool["kind"].getStr() == "tool"
    assert tool["source"].getStr() == "local"
    assert tool["duration_ms"].getInt() == 4
    assert tool["read_first"].getBool() == false
    let mem = stepRow(%*{"type": "tool", "tool": "waku_memory_memory_search",
      "args": %*{"query": "q"}, "output": $(%*{"entries": []})})
    assert mem["kind"].getStr() == "memory"
    assert mem["span"].getStr() == "retrieval"
    assert stepRow(%*{"type": "graph_start"}).kind == JNull
    assert stepRow(%*{"type": "score"}).kind == JNull
    assert stepRow(%*{"type": "node_start"}).kind == JNull

  test "an llm without a cost estimates, a receipt keeps its total":
    let llm = stepRow(%*{"type": "llm", "usage": {"in": 10, "out": 2}})
    assert llm["usd"].getFloat() ==
      llmCost("", "", %*{"in": 10, "out": 2})
    let rec = stepRow(%*{"type": "receipt", "total_usd": 0.5})
    assert rec["total_usd"].getFloat() == 0.5

suite "stored scores":
  test "scores join by turn, newest wins per source and name":
    let turn = %*{"turn_id": "t_1", "events": [
      {"type": "score", "turn_id": "t_1", "source": "judge",
       "name": "overall", "value": 7,
       "ts": "2026-10-05T10:00:00.000+00:00"},
      {"type": "score", "turn_id": "t_1", "source": "judge",
       "name": "overall", "value": 9,
       "ts": "2026-10-05T11:00:00.000+00:00"},
      {"type": "score", "turn_id": "t_9", "source": "judge",
       "name": "overall", "value": 1}]}
    let scores = storedScores(turn, @[])
    assert scores.len == 1
    assert scores[0]["value"].getInt() == 9
    assert storedScores(%*{"turn_id": "t_1", "events": []},
      @[%*{"type": "score", "source": "human", "name": "x",
           "value": 1}]).len == 1

suite "built turns":
  test "steps, dollars, loops, story and errors":
    let turn = %*{"turn_id": "t_1", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "hi", "events": [
        {"type": "gate", "decision": "skip", "ts": "2026-10-05T10:00:00.000+00:00"},
        {"type": "llm", "usage": {"in": 10, "out": 2},
         "stop_reason": "end_turn", "ts": "2026-10-05T10:00:01.000+00:00"},
        {"type": "tool", "tool": "bad", "output": "failed boom",
         "ts": "2026-10-05T10:00:03.000+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    assert built["gate"].getStr() == "skip"
    assert built["tool_calls"].getInt() == 1
    assert built["loops"].getInt() == 1
    assert built["latency_ms"].getInt() == 3000
    assert built["tokens_in"].getInt() == 10
    assert built["errors"].len == 1
    assert built["errors"][0]["tool"].getStr() == "bad"
    assert built["hotspots"]["slowest"].getInt() == 2
    assert built["story"][0]["part"].getStr() == "question"
    assert built["scores"].kind == JArray

  test "session_id rides the payload, null on an old-shape turn":
    # waterfall-chat-reverse T2: buildTurn emits the string when the
    # grouped turn carries one and null when it does not, mirroring
    # delegate_agent/triage_route; every other field is unchanged.
    let withSession = groupTurns(@[
      %*{"type": "turn_start", "turn_id": "t_1", "session_id": "s-1",
          "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi"},
      %*{"type": "llm", "turn_id": "t_1",
          "usage": {"in": 10, "out": 2},
          "ts": "2026-10-05T10:00:01.000+00:00"},
      %*{"type": "turn_end", "turn_id": "t_1",
          "ts": "2026-10-05T10:00:01.000+00:00", "reply": "yo",
          "iterations": 1}])[0]
    let built = buildTurn(withSession, @[], "", "")
    assert built.hasKey("session_id")
    assert built["session_id"].getStr() == "s-1"
    assert built["turn_id"].getStr() == "t_1"
    assert built["user_message"].getStr() == "hi"
    assert built["tokens_in"].getInt() == 10
    let plain = %*{"turn_id": "t_9", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "hi", "events": [
        {"type": "llm", "usage": {"in": 10, "out": 2},
         "stop_reason": "end_turn",
         "ts": "2026-10-05T10:00:01.000+00:00"}]}
    let builtPlain = buildTurn(plain, @[], "", "")
    assert builtPlain.hasKey("session_id")
    assert builtPlain["session_id"].kind == JNull,
      "no session on the turn means null, like delegate_agent"
    assert builtPlain["turn_id"].getStr() == "t_9"
    assert builtPlain["tokens_in"].getInt() == 10

  test "output_truncated rides buildTurn and turns a grounded miss n/a":
    # B4 follow-up: a trace tool event flagged truncated keeps the
    # flag on the buildTurn step row (absent stays absent), the
    # view feeds it to grounded_numbers (would-be FAIL -> n/a),
    # and traceRecord copies it through (args/call_id still leave).
    let rec = traceRecord(%*{"type": "tool", "tool": "gmail_read",
      "args": {"secret": "x"}, "call_id": "c1", "output": "body",
      "output_truncated": true}, "t_trunc")
    assert rec["output_truncated"].getBool() == true
    assert rec["output"].getStr() == "body"
    assert not rec.hasKey("call_id")
    let turn = %*{"turn_id": "t_trunc",
      "ts": "2026-12-11T13:20:02+00:00", "user_message": "brief",
      "reply": "Revenue was $1,200, profit $9,999 and tax $8,888.",
      "events": [
        {"type": "tool", "tool": "gmail_read", "output": "rev 1200",
         "output_truncated": true,
         "ts": "2026-12-11T13:20:03+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    var toolStep = newJNull()
    for s in built["steps"]:
      if s["kind"].getStr() == "tool":
        toolStep = s
    assert toolStep.kind == JObject
    assert toolStep["output_truncated"].getBool() == true
    var grounded = newJNull()
    for sc in built["scores"]:
      if sc["name"].getStr() == "grounded_numbers":
        grounded = sc
    assert grounded.kind == JObject
    assert grounded["value"].kind == JNull, grounded["note"].getStr()
    assert "truncated" in grounded["note"].getStr(),
      grounded["note"].getStr()
    # Absent flag stays absent on the step row.
    let plain = %*{"turn_id": "t_plain",
      "ts": "2026-12-11T13:20:02+00:00", "user_message": "brief",
      "reply": "hi", "events": [
        {"type": "tool", "tool": "gmail_read", "output": "body",
         "ts": "2026-12-11T13:20:03+00:00"}]}
    let builtPlain = buildTurn(plain, @[], "", "")
    for s in builtPlain["steps"]:
      if s["kind"].getStr() == "tool":
        assert not s.hasKey("output_truncated")

suite "delegated waterfall":
  test "delegation, nodes, worker and cost rows in trace order, money once":
    # Completion cost_usd=0.5 wins over the same agent's cost event
    # (0.25): the turn totals 0.5 for that agent, never 0.75 — the
    # `doneAgents` precedence, mirrored in the rows' counted usd.
    let turn = %*{"turn_id": "t_d", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "brief me", "events": [
        {"type": "triage", "route": "brief", "reason": "morning briefing",
         "ts": "2026-10-05T10:00:00.000+00:00"},
        {"type": "node_end", "workflow": "triage", "node": "classify",
         "ms": 120, "error": newJNull(),
         "ts": "2026-10-05T10:00:01.000+00:00"},
        {"type": "route", "workflow": "triage", "router": "gather",
         "target": "delegate_agent", "reason": "brief",
         "ts": "2026-10-05T10:00:02.000+00:00"},
        {"type": "node_end", "workflow": "triage", "node": "gather",
         "ms": 40, "error": newJNull(),
         "ts": "2026-10-05T10:00:03.000+00:00"},
        {"type": "delegation", "workflow": "brief",
         "router": "orchestrator", "target": "brief",
         "reason": "morning briefing", "turn_id": "t_d",
         "ts": "2026-10-05T10:00:04.000+00:00"},
        {"type": "cost", "agent": "brief", "turn_id": "t_d",
         "model": "m", "cost_usd": 0.25, "usage": {"in": 100, "out": 10},
         "ts": "2026-10-05T10:00:05.000+00:00"},
        {"type": "worker_done", "agent": "brief", "turn_id": "t_d",
         "route": "brief", "path": ["brief"], "cost_usd": 0.5,
         "ts": "2026-10-05T10:00:06.000+00:00"},
        {"type": "node_end", "workflow": "triage", "node": "delegate_agent",
         "ms": 2500, "error": newJNull(),
         "ts": "2026-10-05T10:00:07.000+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    let steps = built["steps"]
    var kinds: seq[string] = @[]
    for s in steps:
      kinds.add(s["kind"].getStr())
    assert kinds == @["triage", "node_end", "route", "node_end",
      "delegation", "cost", "worker_done", "node_end"]
    assert steps[1]["span"].getStr() == "node"
    assert steps[1]["node"].getStr() == "classify"
    assert steps[1]["duration_ms"].getInt() == 120
    assert steps[1]["ok"].getBool()
    assert steps[3]["node"].getStr() == "gather"
    assert steps[3]["duration_ms"].getInt() == 40
    assert steps[7]["node"].getStr() == "delegate_agent"
    assert steps[7]["duration_ms"].getInt() == 2500
    assert steps[4]["agent"].getStr() == "brief",
      "the delegation agent is the workflow, as stamped on the wire"
    assert steps[4]["route"].getStr() == "brief"
    assert steps[4]["detail"].getStr() == "brief: morning briefing"
    assert steps[5]["agent"].getStr() == "brief"
    assert steps[5]["priced_usd"].getFloat() == 0.25
    assert steps[5]["usd"].getFloat() == 0.0,
      "superseded by the completion: priced dollars stay, counted are 0"
    assert steps[6]["agent"].getStr() == "brief"
    assert steps[6]["path"].len == 1
    assert steps[6]["path"][0].getStr() == "brief"
    assert steps[6]["usd"].getFloat() == 0.5
    assert steps[6]["priced_usd"].getFloat() == 0.5
    assert steps[6]["ok"].getBool()
    assert built["usd"].getFloat() == 0.5, "delegated dollars once, not both"
    assert built["delegate_agent"].getStr() == "brief"
    assert built["triage_route"].getStr() == "brief"
    proc storyPart(name: string): JsonNode =
      for p in built["story"]:
        if p["part"].getStr() == name:
          return p
      newJNull()
    assert storyPart("triage")["text"].getStr() == "triage brief"
    assert storyPart("triage")["step"].getInt() == 0
    assert storyPart("delegation")["text"].getStr() == "delegated to brief"
    assert storyPart("delegation")["agent"].getStr() == "brief"
    assert steps[storyPart("delegation")["step"].getInt()]["kind"].getStr() ==
      "delegation"

  test "a receipt total adds back the counted delegated dollars":
    # B11: the receipt replaces the model/tool total wholesale, but the
    # delegated dollars the precedence counted (completion 0.5 over a
    # superseded cost 0.25) ride on top, never inside the receipt.
    let turn = %*{"turn_id": "t_b11", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "brief me", "events": [
        {"type": "cost", "agent": "brief", "turn_id": "t_b11",
         "model": "m", "cost_usd": 0.25, "usage": {"in": 100, "out": 10},
         "ts": "2026-10-05T10:00:05.000+00:00"},
        {"type": "worker_done", "agent": "brief", "turn_id": "t_b11",
         "route": "brief", "path": ["brief"], "cost_usd": 0.5,
         "ts": "2026-10-05T10:00:06.000+00:00"},
        {"type": "receipt", "turn_id": "t_b11", "total_usd": 0.5,
         "ts": "2026-10-05T10:00:07.000+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    assert built["usd"].getFloat() == 1.0,
      "receipt 0.5 plus the counted completion 0.5"
    assert built["steps"][0]["usd"].getFloat() == 0.0,
      "the superseded cost still counts 0, so nothing double-counts"
    assert built["steps"][1]["usd"].getFloat() == 0.5

    # Cost-only delegation: the cost row is the counted charge.
    let costOnly = %*{"turn_id": "t_b11c",
      "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "gather",
      "events": [
        {"type": "cost", "agent": "brief", "turn_id": "t_b11c",
         "cost_usd": 0.25, "ts": "2026-10-05T10:00:01.000+00:00"},
        {"type": "worker_done", "agent": "brief", "turn_id": "t_b11c",
         "route": "brief", "path": ["brief"],
         "ts": "2026-10-05T10:00:02.000+00:00"},
        {"type": "receipt", "turn_id": "t_b11c", "total_usd": 0.5,
         "ts": "2026-10-05T10:00:03.000+00:00"}]}
    assert buildTurn(costOnly, @[], "", "")["usd"].getFloat() == 0.75,
      "receipt 0.5 plus the counted cost 0.25"

    # A receipt with no delegation is unchanged.
    let plain = %*{"turn_id": "t_b11p",
      "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi",
      "events": [
        {"type": "llm", "usage": {"in": 10, "out": 2},
         "stop_reason": "end_turn",
         "ts": "2026-10-05T10:00:01.000+00:00"},
        {"type": "receipt", "turn_id": "t_b11p", "total_usd": 0.5,
         "ts": "2026-10-05T10:00:02.000+00:00"}]}
    assert buildTurn(plain, @[], "", "")["usd"].getFloat() == 0.5

  test "cost dollars count when the completion carries none":
    # The live gather/brief shape: the worker's cost line is the only
    # charge and its done line carries no dollars.
    let turn = %*{"turn_id": "t_c", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "gather", "events": [
        {"type": "delegation", "workflow": "brief",
         "router": "orchestrator", "target": "brief",
         "reason": "cover loop", "turn_id": "t_c",
         "ts": "2026-10-05T10:00:00.000+00:00"},
        {"type": "cost", "agent": "brief", "turn_id": "t_c",
         "cost_usd": 0.25,
         "ts": "2026-10-05T10:00:01.000+00:00"},
        {"type": "worker_done", "agent": "brief", "turn_id": "t_c",
         "route": "brief", "path": ["brief"],
         "ts": "2026-10-05T10:00:02.000+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    assert built["usd"].getFloat() == 0.25
    assert built["steps"][1]["usd"].getFloat() == 0.25
    assert built["steps"][1]["priced_usd"].getFloat() == 0.25
    assert not built["steps"][2].hasKey("usd")
    assert built["delegate_agent"].getStr() == "brief"

  test "failed nodes and workers carry their error onto the turn":
    let turn = %*{"turn_id": "t_e", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "x", "events": [
        {"type": "node_end", "node": "gather", "ms": 30, "error": "boom",
         "ts": "2026-10-05T10:00:00.000+00:00"},
        {"type": "worker_error", "agent": "brief", "turn_id": "t_e",
         "message": "brief failed: nope",
         "ts": "2026-10-05T10:00:01.000+00:00"},
        {"type": "delegation_error", "agent": "brief", "turn_id": "t_e",
         "route": "brief", "reason": "cover loop",
         "error": "worker timed out",
         "ts": "2026-10-05T10:00:02.000+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    let steps = built["steps"]
    assert steps[0]["kind"].getStr() == "node_end"
    assert not steps[0]["ok"].getBool()
    assert steps[0]["error"].getStr() == "boom"
    assert steps[1]["kind"].getStr() == "worker_error"
    assert not steps[1]["ok"].getBool()
    assert steps[1]["error"].getStr() == "brief failed: nope"
    assert steps[2]["kind"].getStr() == "delegation_error"
    assert not steps[2]["ok"].getBool()
    assert steps[2]["error"].getStr() == "worker timed out"
    assert built["errors"].len == 3
    assert built["errors"][0]["tool"].getStr() == "gather"
    assert built["errors"][1]["tool"].getStr() == "brief"
    assert built["errors"][1]["error"].getStr() == "brief failed: nope"

  test "cost rows need an agent stamp and price their usage":
    assert stepRow(%*{"type": "cost", "agent": "brief",
      "cost_usd": 0.25})["kind"].getStr() == "cost"
    assert stepRow(%*{"type": "cost", "cost_usd": 0.25}).kind == JNull,
      "an unstamped cost keeps its old behaviour: no row"
    assert stepRow(%*{"type": "cost", "agent": "orchestrator",
      "cost_usd": 0.25}).kind == JNull
    assert stepRow(%*{"type": "cost", "agent": "brief",
      "cost": 0.25})["usd"].getFloat() == 0.25,
      "the older `cost` key prices the row when `cost_usd` is absent"
    let priced = stepRow(%*{"type": "cost", "agent": "brief",
      "provider": "p", "model": "m",
      "usage": {"in": 10, "out": 2}}, @[], "p", "m")
    assert priced["usd"].getFloat() == llmCost("p", "m",
      %*{"in": 10, "out": 2})
    let node = stepRow(%*{"type": "node_end", "node": "classify",
      "ms": 120, "error": newJNull()})
    assert node["kind"].getStr() == "node_end"
    assert node["span"].getStr() == "node"
    assert node["duration_ms"].getInt() == 120
    assert node["ok"].getBool()
    let del = stepRow(%*{"type": "delegation", "workflow": "brief",
      "target": "brief", "reason": "r"})
    assert del["agent"].getStr() == "brief"
    assert del["route"].getStr() == "brief"
    assert del["detail"].getStr() == "brief: r"

  test "a plain turn names no delegate and gains no story part":
    let turn = %*{"turn_id": "t_1", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "hi", "events": [
        {"type": "gate", "decision": "skip",
         "ts": "2026-10-05T10:00:00.000+00:00"},
        {"type": "llm", "usage": {"in": 10, "out": 2},
         "stop_reason": "end_turn",
         "ts": "2026-10-05T10:00:01.000+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    assert built.hasKey("delegate_agent")
    assert built["delegate_agent"].kind == JNull
    assert built["triage_route"].kind == JNull
    for p in built["story"]:
      assert p["part"].getStr() notin ["triage", "delegation"]

  test "the delegate_agent route names the agent when no edge landed":
    # Fail-open left no delegation event in the trace; the route to
    # `delegate_agent` still carries the picked agent as its reason.
    let turn = %*{"turn_id": "t_r", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "brief me", "events": [
        {"type": "route", "workflow": "triage", "router": "gather",
         "target": "delegate_agent", "reason": "brief",
         "ts": "2026-10-05T10:00:00.000+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    assert built["delegate_agent"].getStr() == "brief"
    assert built["triage_route"].kind == JNull
    var found = newJNull()
    for p in built["story"]:
      if p["part"].getStr() == "delegation":
        found = p
    assert found["text"].getStr() == "delegated to brief"
    assert found["agent"].getStr() == "brief"
    assert found["step"].getInt() == 0

  test "a stamped tool row carries its agent; unstamped is unchanged":
    # T3: a worker's tool call lands in the trace stamped by agent
    # (the parent stamps every child line), so the row can attribute
    # it. A row nobody stamped gains no key at all — its shape is
    # byte-identical to before.
    let stamped = stepRow(%*{"type": "tool", "tool": "echo",
      "agent": "brief", "duration_ms": 4, "output": "hi"})
    assert stamped["kind"].getStr() == "tool"
    assert stamped["agent"].getStr() == "brief"
    let plain = stepRow(%*{"type": "tool", "tool": "echo",
      "duration_ms": 4, "output": "hi"})
    assert plain["kind"].getStr() == "tool"
    assert not plain.hasKey("agent")

  test "a worker completion echo does not duplicate the engine node row":
    # Live shape (2026-12-11): the worker's synthesized completion line
    # lands as an agent-stamped node_end with no ms, and the
    # orchestrator engine emits its own timed node_end for the same
    # delegate node. One row survives: the engine's timed one.
    let turn = %*{"turn_id": "t_dup", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "brief me", "events": [
        {"type": "delegation", "workflow": "brief",
         "router": "orchestrator", "target": "brief",
         "turn_id": "t_dup", "ts": "2026-10-05T10:00:01.000+00:00"},
        {"type": "node_end", "node": "delegate_agent", "reply_len": 3104,
         "agent": "brief", "turn_id": "t_dup",
         "ts": "2026-10-05T10:00:30.000+00:00"},
        {"type": "worker_done", "agent": "brief", "turn_id": "t_dup",
         "route": "brief", "path": ["brief"],
         "ts": "2026-10-05T10:00:30.500+00:00"},
        {"type": "node_end", "workflow": "triage", "node": "delegate_agent",
         "ms": 31219, "error": newJNull(),
         "ts": "2026-10-05T10:00:31.000+00:00"}]}
    let built = buildTurn(turn, @[], "", "")
    var kinds: seq[string] = @[]
    for s in built["steps"]:
      kinds.add(s["kind"].getStr())
    assert kinds == @["delegation", "worker_done", "node_end"]
    let nodeRow = built["steps"][2]
    assert nodeRow["node"].getStr() == "delegate_agent"
    assert nodeRow["duration_ms"].getInt() == 31219

  test "graphOf keeps the root segment when a later graph runs in the turn":
    # Live shape: triage ends, then a gather graph runs inside the
    # fail-open loop — the headline must stay triage's segment, not
    # the last graph_end in the window.
    let events = %*[
      {"type": "graph_start", "workflow": "triage"},
      {"type": "node_start", "workflow": "triage", "node": "classify"},
      {"type": "node_start", "workflow": "triage", "node": "gather"},
      {"type": "node_start", "workflow": "triage",
       "node": "delegate_agent"},
      {"type": "graph_end", "workflow": "triage", "ms": 4082,
       "path": ["classify", "check_calendar", "gather", "delegate_agent"],
       "steps": 4},
      {"type": "graph_start", "workflow": "gather"},
      {"type": "node_start", "workflow": "gather", "node": "scan_github"},
      {"type": "node_start", "workflow": "gather", "node": "synthesize"},
      {"type": "graph_end", "workflow": "gather", "ms": 11482,
       "path": ["scan_github", "synthesize"], "steps": 2}]
    let g = graphOf(events)
    assert g["workflow"].getStr() == "triage"
    assert g["ms"].getInt() == 4082
    assert g["path"].len == 4
    assert g["path"][3].getStr() == "delegate_agent"

suite "turn-eval wiring":
  test "build_turn runs the five code checks, then stored scores":
    let turn = %*{"turn_id": "t_9", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "hi", "reply": "Forty-two.", "events": []}
    let extra = @[%*{"type": "score", "source": "judge",
      "name": "overall", "value": 0.8, "note": "fine",
      "ts": "2026-10-05T10:00:01.000+00:00"}]
    let built = buildTurn(turn, @[], "", "", extra)
    assert built["scores"].len == 6
    assert built["scores"][0]["name"].getStr() == "spend_claim"
    assert built["scores"][4]["name"].getStr() == "under_budget"
    for s in built["scores"][0 .. 4]:
      assert s["source"].getStr() == "code"
    assert built["scores"][4]["value"].getFloat() == 1.0
    assert built["scores"][5]["source"].getStr() == "judge"

  test "your_turns counts the checks the page just ran":
    let turn = %*{"turn_id": "t_9", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "hi", "reply": "Forty-two.", "events": []}
    let built = buildTurn(turn, @[], "", "")
    let (okN, nowMs) = parseTsMs("2026-10-06T00:00:00.000+00:00")
    assert okN
    let yt = yourTurns(@[built], "7d", nowMs)
    proc checkRow(name: string): JsonNode =
      for c in yt["checks"]:
        if c["name"].getStr() == name:
          return c
      newJNull()
    assert yt["turns"].getInt() == 1
    assert checkRow("under_budget")["passed"].getInt() == 1
    assert checkRow("one_report")["na"].getInt() == 1

proc toolEv(tool, output, ts: string): JsonNode =
  %*{"type": "tool", "tool": tool, "args": %*{"query": "q"},
      "output": output, "ts": ts, "call_id": "t1", "duration_ms": 3}

suite "tool stats":
  test "sources sort out and windows filter":
    let events = @[
      toolEv("treg_call", $(%*{"cost_usd": 0.007, "provider": "tomba",
        "endpoint_id": "tomba.email.find"}), "2026-10-05T10:00:00.000+00:00"),
      toolEv("waku_memory_memory_search",
        $(%*{"entries": [{"id": "a"}], "retrieval_trace_id": "rt1"}),
        "2026-10-05T10:00:00.000+00:00"),
      toolEv("echo", "hi", "2026-10-05T10:00:00.000+00:00"),
      toolEv("echo", "old", "2020-01-01T00:00:00.000+00:00")]
    let (okN, nowMs) = parseTsMs("2026-10-06T00:00:00.000+00:00")
    assert okN
    let stats = toolStats(events, @[], "7d", nowMs)
    assert stats["treg"]["calls"].getInt() == 1
    assert stats["treg"]["usd"].getFloat() == 0.007
    assert stats["treg"]["endpoints"][0]["endpoint_id"].getStr() ==
      "tomba.email.find"
    assert stats["waku_memory"]["calls"].getInt() == 1
    assert stats["waku_memory"]["recent_queries"][0]["query"].getStr() == "q"
    assert stats["other"]["tools"][0]["tool"].getStr() == "echo"
    assert stats["other"]["tools"][0]["calls"].getInt() == 1,
      "the 2020 call falls outside 7d"
    assert stats["other"]["tools"][0]["usd"].kind == JNull,
      "unpriced tools read null, never zero"

suite "spend":
  test "estimates, exact receipts and tool dollars add up":
    let home = freshHome("obs-spend")
    writeFile(home / "usage.jsonl",
      $(%*{"ts": "2026-10-05T10:00:00.000+00:00", "provider": "p",
           "model": "m", "kind": "loop", "turn_id": "t_1",
           "in": 10, "out": 2}) & "\n")
    let receipt = %*{"type": "receipt", "turn_id": "t_1",
      "ts": "2026-10-05T10:00:00.000+00:00",
      "model": {"estimate": false, "usd": 0.5}, "total_usd": 0.6}
    let items = spendItems(home, @[receipt], @[])
    assert items.len == 1, "the exact receipt replaces the ledger row"
    assert items[0]["usd"].getFloat() == 0.5
    assert items[0]["charged"].getBool()
    let totals = spendTotals(items, -1, @[receipt])
    assert totals["model_usd"].getFloat() == 0.5
    assert totals["total_usd"].getFloat() == 0.5
    assert totals["charged_usd"].getFloat() == 0.5
    assert totals["charged_turns"].getInt() == 1
    let bare = spendTotals(@[], -1, @[])
    assert bare["charged_usd"].kind == JNull
    assert bare["estimated_usd"].getFloat() == 0.0
    removeDir(home)

suite "summary":
  test "four cards from turns, tools, ledger and spend":
    let home = freshHome("obs-summary")
    let turn = %*{"turn_id": "t_1", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "hi", "loops": 2, "gate": "retrieve", "kept": 1,
      "usd": 0.1, "steps": []}
    let tools = %*{"treg": {"tools": []},
      "waku_memory": {"tools": [
        {"tool": "memory_search", "calls": 2, "errors": 0,
         "span": "retrieval", "avg_results": 3.0},
        {"tool": "memory_remember", "calls": 1, "errors": 0,
         "span": "memory_write"}]},
      "other": {"tools": []}}
    let (okN, nowMs) = parseTsMs("2026-10-06T00:00:00.000+00:00")
    assert okN
    let s = summary(home, @[], @[turn], tools, "7d", nowMs, @[])
    assert s["turns"]["count"].getInt() == 1
    assert s["turns"]["avg_loops"].getFloat() == 2.0
    assert s["memory"]["retrievals"].getInt() == 2
    assert s["memory"]["writes"].getInt() == 1
    assert s["memory"]["gate_retrieve"].getInt() == 1
    removeDir(home)

suite "your turns":
  test "checks read stored scores, judge row counts verdicts":
    let turns = @[%*{"turn_id": "t_1", "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "hi",
      "scores": [%*{"source": "code", "name": "spend_claim", "value": 1,
                    "note": "ok"},
                 %*{"source": "judge", "name": "overall", "value": 0.8,
                    "note": "fine"}]}]
    let (okN, nowMs) = parseTsMs("2026-10-06T00:00:00.000+00:00")
    assert okN
    let yt = yourTurns(turns, "7d", nowMs)
    proc checkRow(name: string): JsonNode =
      for c in yt["checks"]:
        if c["name"].getStr() == name:
          return c
      newJNull()
    assert yt["turns"].getInt() == 1
    assert checkRow("spend_claim")["passed"].getInt() == 1
    assert checkRow("one_report")["na"].getInt() == 1
    assert yt["judge"]["passed"].getInt() == 1

suite "turns report":
  test "the table, then every failing turn with its note":
    let home = freshHome("obs-turns-report")
    writeFile(home / "traces" / "2026-10-05.jsonl", [
      $(%*{"type": "turn_start", "turn_id": "t_r1",
           "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi"}),
      $(%*{"type": "tool", "turn_id": "t_r1", "tool": "treg_call",
           "args": {},
           "output": "{\"endpoint_id\": \"tomba.x\", \"cost_usd\": 0.0089}",
           "ts": "2026-10-05T10:00:01.000+00:00"}),
      $(%*{"type": "turn_end", "turn_id": "t_r1",
           "ts": "2026-10-05T10:00:02.000+00:00",
           "reply": "The research cost $0.00.", "iterations": 1}),
      $(%*{"type": "turn_start", "turn_id": "t_r2",
           "ts": "2026-10-05T11:00:00.000+00:00", "user_message": "hi"}),
      $(%*{"type": "turn_end", "turn_id": "t_r2",
           "ts": "2026-10-05T11:00:01.000+00:00",
           "reply": "Forty-two.", "iterations": 1})].join("\n") & "\n")
    let text = turnsReport(home, "7d", 1791288000000'i64)
    assert ("Your turns, the last 7 days: 2 turn(s) in " & home /
      "traces") in text, text
    assert "spend_claim" in text
    assert "Failing turns: 1" in text, text
    assert "t_r1  spend_claim: reply says $0.00" in text, text
    assert "\"hi\"" in text
    assert "No failing turns." notin text
    let garbage = turnsReport(home, "garbage", 1791288000000'i64)
    assert "the last 7 days" in garbage
    removeDir(home)

suite "evals info":
  test "no checkout says so, a checkout counts":
    let home = freshHome("obs-evals")
    let bare = evalsInfo(home, "")
    assert bare["deterministic"].kind == JNull
    assert bare["judge_suites"].kind == JNull
    let repo = getTempDir() / "obs-repo"
    if dirExists(repo):
      removeDir(repo)
    createDir(repo / "evals" / "deterministic")
    createDir(repo / "evals" / "judge")
    writeFile(repo / "evals" / "deterministic" / "test_a.py",
      "def test_one():\n    pass\n")
    writeFile(repo / "evals" / "judge" / "test_b.py", "x = 1\n")
    let full = evalsInfo(home, repo)
    assert full["deterministic"]["files"].getInt() == 1
    assert full["deterministic"]["tests"].getInt() == 1
    assert full["judge_suites"] == %*["b"]
    removeDir(home)
    removeDir(repo)

suite "payload":
  test "every key lands, turns newest first":
    let home = freshHome("obs-payload")
    writeTrace(home, "t.jsonl", @[
      $(%*{"type": "turn_start", "turn_id": "t_1",
           "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi"}),
      $(%*{"type": "llm", "turn_id": "t_1",
           "ts": "2026-10-05T10:00:01.000+00:00",
           "usage": {"in": 10, "out": 2}, "stop_reason": "end_turn"}),
      $(%*{"type": "turn_end", "turn_id": "t_1",
           "ts": "2026-10-05T10:00:02.000+00:00", "reply": "yo",
           "iterations": 1})])
    let (okN, nowMs) = parseTsMs("2026-10-06T00:00:00.000+00:00")
    assert okN
    let p = payload(home, "p", "m", "7d", nowMs, @[], "")
    for key in ["generated_at", "summary", "spend_by_day", "trace_files",
        "trace_file", "trace_errors", "turns", "tools", "memory", "spend",
        "evals"]:
      assert p.hasKey(key), "payload carries " & key
    assert p["turns"].len == 1
    assert p["turns"][0]["turn_id"].getStr() == "t_1"
    assert p["turns"][0]["judge_offer"].kind == JNull
    assert "your_turns" in p["evals"]
    removeDir(home)

  test "built turns are not rebuilt while traces are unchanged":
    # B7 continued: building every turn (steps + five checks + skill
    # matching per turn) dominated the observability payload at idle.
    # While no trace file changed, a repeat payload must reuse the
    # built turns; an appended event rebuilds exactly once.
    let home = freshHome("obs-built-cache")
    writeTrace(home, "t.jsonl", @[
      $(%*{"type": "turn_start", "turn_id": "t_1",
           "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi"}),
      $(%*{"type": "turn_end", "turn_id": "t_1",
           "ts": "2026-10-05T10:00:02.000+00:00", "reply": "yo",
           "iterations": 1})])
    let start = buildTurnsCount()
    discard payload(home, "", "", "all", 0)
    assert buildTurnsCount() - start == 1
    discard payload(home, "", "", "all", 0)
    assert buildTurnsCount() - start == 1
    writeTrace(home, "t.jsonl", @[
      $(%*{"type": "turn_start", "turn_id": "t_1",
           "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi"}),
      $(%*{"type": "turn_end", "turn_id": "t_1",
           "ts": "2026-10-05T10:00:02.000+00:00", "reply": "yo",
           "iterations": 1}),
      $(%*{"type": "turn_start", "turn_id": "t_2",
           "ts": "2026-10-05T10:01:00.000+00:00", "user_message": "again"})])
    discard payload(home, "", "", "all", 0)
    assert buildTurnsCount() - start == 2
    removeDir(home)

suite "S18 recorded stamps decide research":

  test "groupTurns copies skills and decision off turn_start only":
    let events = @[
      %*{"type": "turn_start", "turn_id": "t_1",
          "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "hi",
          "skills": @["swim@0123456789abcdef"],
          "decision": {"route": "full", "skill": "swim",
                       "retrieve": true, "source": "decision"}},
      %*{"type": "turn_end", "turn_id": "t_1",
          "ts": "2026-10-05T10:00:01.000+00:00", "reply": "yo",
          "iterations": 1},
      %*{"type": "turn_start", "turn_id": "t_2", "user_message": "old"},
      %*{"type": "turn_end", "turn_id": "t_2", "reply": "done",
          "iterations": 1}]
    let turns = groupTurns(events)
    assert turns[0]["skills"][0].getStr() == "swim@0123456789abcdef"
    assert turns[0]["decision"]["skill"].getStr() == "swim"
    assert turns[0]["decision"]["source"].getStr() == "decision"
    assert not turns[1].hasKey("skills")
    assert not turns[1].hasKey("decision")

  proc researchHome(name: string, startLine: JsonNode): string =
    result = freshHome(name)
    createDir(result / "skills" / "research-report")
    writeFile(result / "skills" / "research-report" / "SKILL.md",
      "---\nname: research-report\ndescription: research competitors deeply\n---\n\nWrite it.\n")
    writeTrace(result, "t.jsonl", @[$startLine,
      $(%*{"type": "tool", "tool": "search_web", "turn_id": "t_1",
           "args": {"query": "q"}, "output": "hits",
           "ts": "2026-10-05T10:00:01.000+00:00"}),
      $(%*{"type": "turn_end", "turn_id": "t_1",
           "ts": "2026-10-05T10:00:02.000+00:00", "reply": "plain answer",
           "iterations": 1})])

  proc oneReportNote(home: string): string =
    let p = payload(home, "", "", "all", 0)
    for s in p["turns"][0]["scores"]:
      if s["name"].getStr() == "one_report":
        return s["note"].getStr()
    "missing"

  test "recorded stamps win over the recompute that would say research":
    # The message matches research-report by token overlap, so today's
    # recompute calls it research. The turn recorded a different skill
    # (and a decision naming it): the record is what the turn loaded.
    let start = %*{"type": "turn_start", "turn_id": "t_1",
      "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "research competitors deeply please",
      "skills": @["swim@0123456789abcdef"],
      "decision": {"route": "full", "skill": "swim", "retrieve": true,
                   "source": "decision"}}
    let home = researchHome("obs-s18-recorded", start)
    assert oneReportNote(home) == "not a research turn"
    removeDir(home)

  test "a decision with no stamps is a recorded no-skill, not a recompute":
    let start = %*{"type": "turn_start", "turn_id": "t_1",
      "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "research competitors deeply please",
      "decision": {"route": "full", "skill": nil, "retrieve": false,
                   "source": "decision"}}
    let home = researchHome("obs-s18-nostamps", start)
    assert oneReportNote(home) == "not a research turn"
    removeDir(home)

  test "a historic turn without stamps or decision recomputes as today":
    let start = %*{"type": "turn_start", "turn_id": "t_1",
      "ts": "2026-10-05T10:00:00.000+00:00",
      "user_message": "research competitors deeply please"}
    let home = researchHome("obs-s18-historic", start)
    assert oneReportNote(home) ==
      "a research turn with no report saved and none in the reply"
    removeDir(home)
