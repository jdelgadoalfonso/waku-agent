## Lot 3 T3.4 tests: per-agent observability aggregates from the same trace.
## Offline only: pure JSON in temp homes, no network, no `.waku/` writes.

import std/json
import std/os
import std/strutils
import std/unittest

import ../src/observability

suite "lot 3 t3.4 per-agent observability":
  test "empty trace reads no agents":
    check agentsSummary(@[]) == newJArray()

  test "worker rows aggregate per agent with cost and last route":
    let events = @[
      %*{"type": "delegation", "workflow": "brief",
         "router": "orchestrator", "target": "full_agent",
         "agent": "brief", "trace_id": "tr1", "turn_id": "tu1"},
      %*{"type": "worker_done", "agent": "brief",
         "trace_id": "tr1", "turn_id": "tu1",
         "route": "full_agent", "reason": "cover loop",
         "path": ["full_agent"], "cost": 0.01}
    ]
    let rows = agentsSummary(events)
    check rows.len == 1
    check rows[0]["agent"].getStr() == "brief"
    check rows[0]["last_route"].getStr() == "full_agent"

  test "cost sums every event and turns count distinct turn ids":
    let events = @[
      %*{"type": "cost", "agent": "gather", "turn_id": "tu1",
         "cost": 0.25},
      %*{"type": "cost", "agent": "gather", "turn_id": "tu1",
         "cost_usd": 0.75},
      %*{"type": "cost", "agent": "gather", "turn_id": "tu2",
         "cost_usd": 1, "cost": "free"},
      # Both keys numeric name ONE charge: counted once, never twice.
      %*{"type": "cost", "agent": "gather", "turn_id": "tu2",
         "cost": 0.5, "cost_usd": 0.5}
    ]
    let rows = agentsSummary(events)
    check rows.len == 1
    check rows[0]["turns"].getInt() == 2
    check rows[0]["cost"].getFloat() == 2.5

  test "a message names the worker end, never the orchestrator":
    let events = @[
      %*{"type": "message", "from": "gather", "to": "orchestrator",
         "turn_id": "tu1", "kind": "partial"},
      %*{"type": "message", "from": "orchestrator", "to": "brief",
         "turn_id": "tu1", "kind": "task"}
    ]
    let rows = agentsSummary(events)
    check rows.len == 2
    check rows[0]["agent"].getStr() == "gather"
    check rows[1]["agent"].getStr() == "brief"

  test "plumbing and unnamed shapes earn no row":
    let events = @[
      %*{"type": "turn_start", "turn_id": "tu1"},
      %*{"type": "llm", "turn_id": "tu1"},
      %*{"type": "worker_done", "turn_id": "tu1"},
      newJNull()
    ]
    check agentsSummary(events) == newJArray()

  test "any stamped worker kind counts, not only worker_done":
    let events = @[
      %*{"type": "node_end", "agent": "gather", "turn_id": "tu1",
         "route": "quick"}
    ]
    let rows = agentsSummary(events)
    check rows.len == 1
    check rows[0]["agent"].getStr() == "gather"
    check rows[0]["turns"].getInt() == 1
    check rows[0]["last_route"].getStr() == "quick"

  test "pid keeps newest non-zero and state follows terminal":
    let events = @[
      %*{"type": "delegation", "workflow": "brief",
         "router": "orchestrator", "target": "full_agent",
         "agent": "brief", "trace_id": "tr1", "turn_id": "tu1",
         "pid": 1234},
      %*{"type": "worker_done", "agent": "brief",
         "trace_id": "tr1", "turn_id": "tu1",
         "route": "full_agent", "pid": 1234, "cost": 0.01}
    ]
    let rows = agentsSummary(events)
    check rows.len == 1
    check rows[0]["pid"].getInt() == 1234
    check rows[0]["state"].getStr() == "done"

  test "running until terminal, pid null when unnamed":
    let running = agentsSummary(@[
      %*{"type": "delegation", "workflow": "brief",
         "router": "orchestrator", "target": "full_agent",
         "agent": "brief", "turn_id": "tu1"}
    ])
    check running[0]["state"].getStr() == "running"
    check running[0]["pid"].kind == JNull
    let costOnly = agentsSummary(@[
      %*{"type": "cost", "agent": "gather", "turn_id": "tu1",
         "cost": 0.5}
    ])
    check costOnly[0]["state"].getStr() == "running"

  test "the payload carries the rows and loses no key it served":
    let home = getTempDir() / "obs-t34-payload"
    if dirExists(home):
      removeDir(home)
    createDir(home / "traces")
    writeFile(home / "traces" / "2026-10-05.jsonl", @[
      $(%*{"type": "delegation", "workflow": "brief",
           "router": "orchestrator", "target": "full_agent",
           "turn_id": "tu1", "ts": "2026-10-05T10:00:00.000+00:00"}),
      $(%*{"type": "worker_done", "agent": "brief", "turn_id": "tu1",
           "route": "full_agent", "cost": 0.02,
           "ts": "2026-10-05T10:00:01.000+00:00"})
    ].join("\n") & "\n")
    let p = payload(home, "p", "m", "7d", 1760000000000'i64)
    check p["agents"].len == 1
    check p["agents"][0]["agent"].getStr() == "brief"
    check p["agents"][0]["turns"].getInt() == 1
    check p["agents"][0]["last_route"].getStr() == "full_agent"
    check p["agents"][0]["cost"].getFloat() == 0.02
    # Additive: every key the page already read is still served.
    for key in ["generated_at", "summary", "spend_by_day", "turns",
        "tools", "memory", "spend", "evals"]:
      check p.hasKey(key)
    removeDir(home)

  test "delegation_error never flips state and adds no cost":
    let events = @[
      %*{"type": "delegation", "workflow": "gather",
         "router": "orchestrator", "target": "gather",
         "trace_id": "tr1", "turn_id": "tu1"},
      %*{"type": "worker_done", "agent": "gather",
         "trace_id": "tr1", "turn_id": "tu1",
         "route": "gather", "path": ["gather"], "cost": 0.02},
      %*{"type": "delegation_error", "agent": "gather",
         "trace_id": "tr1", "turn_id": "tu1",
         "error": "worker exit code 1"}
    ]
    let rows = agentsSummary(events)
    check rows.len == 1
    check rows[0]["agent"].getStr() == "gather"
    check rows[0]["state"].getStr() == "done"
    check rows[0]["cost"].getFloat() == 0.02
    check rows[0]["turns"].getInt() == 1

  test "delegation_error alone ends a running worker":
    # Live 2026-12-10: a timed-out brief worker never sent a terminal
    # child line, so the panel card stayed "running" forever. A
    # delegation_error with no worker_done before it IS the end of
    # the story; after a worker_done it stays a late annotation.
    let rows = agentsSummary(@[
      %*{"type": "delegation", "workflow": "brief",
         "router": "orchestrator", "target": "brief",
         "trace_id": "tr1", "turn_id": "tu1"},
      %*{"type": "delegation_error", "agent": "brief", "pid": 4242,
         "trace_id": "tr1", "turn_id": "tu1",
         "error": "worker timed out"}
    ])
    check rows.len == 1
    check rows[0]["state"].getStr() == "done"
    check rows[0]["pid"].getInt() == 4242

  test "a delegated turn in the payload names its agent and totals once":
    # The waterfall half of the same trace: delegation/node/worker/cost
    # rows ride the built turn, the story names the delegate, and the
    # per-agent roll-up above keeps summing the agent's own events.
    let home = getTempDir() / "obs-delegated-turn"
    if dirExists(home):
      removeDir(home)
    createDir(home / "traces")
    writeFile(home / "traces" / "2026-10-05.jsonl", @[
      $(%*{"type": "turn_start", "turn_id": "tu1",
           "ts": "2026-10-05T10:00:00.000+00:00", "user_message": "brief me"}),
      $(%*{"type": "triage", "turn_id": "tu1", "route": "brief",
           "reason": "morning briefing",
           "ts": "2026-10-05T10:00:01.000+00:00"}),
      $(%*{"type": "delegation", "workflow": "brief",
           "router": "orchestrator", "target": "brief",
           "reason": "morning briefing", "turn_id": "tu1",
           "ts": "2026-10-05T10:00:02.000+00:00"}),
      $(%*{"type": "cost", "agent": "brief", "turn_id": "tu1",
           "cost_usd": 0.25,
           "ts": "2026-10-05T10:00:03.000+00:00"}),
      $(%*{"type": "worker_done", "agent": "brief", "turn_id": "tu1",
           "route": "brief", "path": ["brief"],
           "ts": "2026-10-05T10:00:04.000+00:00"}),
      $(%*{"type": "node_end", "turn_id": "tu1", "node": "delegate_agent",
           "ms": 2500, "error": newJNull(),
           "ts": "2026-10-05T10:00:05.000+00:00"}),
      $(%*{"type": "turn_end", "turn_id": "tu1",
           "ts": "2026-10-05T10:00:06.000+00:00", "reply": "briefing",
           "iterations": 1})
    ].join("\n") & "\n")
    let p = payload(home, "p", "m", "7d", 1760000000000'i64)
    check p["turns"].len == 1
    check p["turns"][0]["delegate_agent"].getStr() == "brief"
    check p["turns"][0]["usd"].getFloat() == 0.25
    var kinds: seq[string] = @[]
    for s in p["turns"][0]["steps"]:
      kinds.add(s["kind"].getStr())
    check kinds == @["triage", "delegation", "cost", "worker_done", "node_end"]
    var storyText = ""
    for part in p["turns"][0]["story"]:
      storyText &= part["text"].getStr() & "|"
    check "delegated to brief" in storyText
    check p["agents"].len == 1
    check p["agents"][0]["agent"].getStr() == "brief"
    check p["agents"][0]["cost"].getFloat() == 0.25
    removeDir(home)
