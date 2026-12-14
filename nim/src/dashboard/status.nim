## The `/api/data` status document: every section builder behind
## `statusPayload` (turns, graph, state rows, skills, tools,
## providers, connections, traces, eval report), plus the trace
## cursor reads `handleGet` answers `/api/events` with. Moved
## verbatim out of `dashboard.nim` (module-split slice 2, T5);
## `dashboard.nim` imports and re-exports this module so
## `import dashboard` keeps every name it had.

import std/algorithm
import std/json
import std/math
import std/os
import std/sequtils
import std/strutils
import std/tables
import std/times

import db_connector/db_sqlite

import ../app
import ../calendar
import ../catalog
import ../client
import ../config
import ../connect
import ../db
import ../delegate
import ../episodes
import ../factstore
import ../gmail
import ../google_auth
import ../graph/hostfns
import ../graph/plugins
import ../integrations
import ../key_locations
import ../memory_admin
import ../memory_live
import ../observability
import ../pricing
import ../providers
import ../rungraph
import ../selfinventory
import ../skills except FetchFn
import ../tools
import ../wire
from ../graph/agents import agentKind
from ../graph/inventory import inventoryEntries, SkillStatus
from ../graph/registry import enabledWorkflows, defaultPlugins,
  parsePluginList, workflowNames
import ./deps

proc tracePath*(home, today: string): string =
  ## Today's trace file, like `events_since`: `<home>/traces/<date>.jsonl`.
  let day = if today.len > 0: today else: format(now(), "yyyy-MM-dd")
  home / "traces" / day & ".jsonl"

proc readTraceEvents*(home: string): (seq[JsonNode], seq[string]) =
  ## Every trace event in every `<home>/traces/*.jsonl`, oldest file
  ## first; bad lines are skipped, like every other reader here. Returns
  ## the events plus the sorted file paths (Python's `trace_files`).
  ## Delegates to observability's cached reader (B7): `statusPayload`
  ## calls this from three sections per poll, and repeat polls at idle
  ## now stat the files instead of re-parsing every one of them.
  let (events, files) = cachedTraceEvents(home)
  result = (events, files)

proc safeInt(n: JsonNode): int =
  ## Ledger numbers default to 0 when missing or mistyped, like Python's
  ## `dict.get(key, 0)` (the traces are append-only and hand-editable).
  case n.kind
  of JInt: int(n.getBiggestInt())
  of JFloat: int(n.getFloat())
  else: 0

proc overviewMode*(turns: JsonNode): string =
  ## Lot 3 T3.1: Overview dual mode from the newest turn's `graph.route`.
  ## `"graph"` when the last turn carries a non-empty route, else `"loop"`.
  ## Pure and offline, so the dashboard can expand `archSVG` for loop turns
  ## and `graphPanel` for graph-plugin turns. Missing/null shapes read loop.
  if turns.kind != JArray or turns.len == 0:
    return "loop"
  let g = turns[0].jget("graph")
  if g.kind == JObject and g.jget("route").getStr().len > 0:
    return "graph"
  return "loop"

proc agentsOverview*(roster: seq[string]): JsonNode =
  ## Lot 3 T3.2: agents panel payload from the registry describe.
  ## One row per roster agent `{name, kind, pid, state, cost, last_route}`.
  ## Live fields default to idle/empty: the supervisor trace aggregation
  ## (T3.3/T3.4) fills pid/state/cost/last_route, this slice only lists
  ## the runnable roster and their shape. Unknown names are skipped, so
  ## an empty roster reads as an empty panel, never as an error.
  result = newJArray()
  for name in roster:
    let kind = agentKind(name)
    if kind.len == 0:
      continue
    result.add(%*{"name": name,
                   "kind": kind,
                   "pid": newJNull(),
                   "state": "idle",
                   "cost": 0,
                   "last_route": ""})

proc mergeLiveAgents*(rows: JsonNode, liveAgents: JsonNode): JsonNode =
  ## Overlay live trace fields onto the roster rows, by agent
  ## name. Copies `cost`/`last_route` (lot 4) plus `pid`/`state` (live
  ## tracking): a live `pid` of 0/null leaves the registry default, an
  ## empty `last_route`/`state` leaves the default, everything else
  ## overwrites. Pure so the panel merge is pinnable without a home dir.
  result = copy(rows)
  var liveByName = initTable[string, JsonNode]()
  if liveAgents.kind == JArray:
    for r in liveAgents:
      if r.kind == JObject:
        liveByName[r.jget("agent").getStr()] = r
  for row in result.mitems:
    if row.kind != JObject:
      continue
    let live = liveByName.getOrDefault(row.jget("name").getStr(), nil)
    if live.isNil:
      continue
    row["cost"] = copy(live.jget("cost"))
    if live.jget("last_route").getStr().len > 0:
      row["last_route"] = copy(live.jget("last_route"))
    let pid = live.jget("pid")
    if pid.kind == JInt and pid.getBiggestInt() != 0:
      row["pid"] = copy(pid)
    elif pid.kind == JFloat and pid.getFloat() != 0.0:
      row["pid"] = copy(pid)
    if live.jget("state").getStr().len > 0:
      row["state"] = copy(live.jget("state"))

proc turnSection*(home, provider, model: string,
                  providers: seq[Provider]): (JsonNode, JsonNode, JsonNode) =
  ## `(turns, stats)` from the trace events — port of the turns-grouping
  ## + stats block in Python `collect()`: events between `turn_start` and
  ## `turn_end` become one turn (gate, llm calls, tools, graph route,
  ## receipt, reply); each turn pays its latency (first-to-last stamp) and
  ## its repriced cost, and `stats` aggregates the FULL list while `turns`
  ## serves at most the newest 50. Always arrays — the Loop tab reads
  ## `d.turns.length` with no fallback, so `undefined` here is the
  ## `TypeError` that blanks the page.
  ##
  ## Three deliberate divergences: tool rows read `statusOf` (the port's
  ## ok/error classifier — the `warn` middle state has no seam in
  ## `app.statusOf`, so warn-ish outputs read ok), pricing never
  ## touches the network (Python warms the catalog cache; `priceFor`
  ## reads it as-is, offline), and a turn's `receipt` is the one `app`
  ## RECORDED (Python's `collect()` never reads the `receipt` trace event,
  ## so the port surfaces the recorded line instead of recomputing it).
  ## Repricing does not change: `cost` still comes from this turn's own
  ## `llm_calls` at the provider estimate, receipt or not.
  let (events, files) = readTraceEvents(home)
  let fileCount = files.len
  var turns: seq[JsonNode] = @[]
  var current = newJNull()
  for ev in events:
    let typ = ev.jget("type").getStr()
    if typ == "turn_start":
      current = %*{"user_message": ev.jget("user_message").getStr(),
                   "ts": ev.jget("ts").getStr(), "gate": newJNull(),
                   "llm_calls": newJArray(), "tools": newJArray(),
                   "reply": newJNull()}
    elif current.kind != JObject:
      continue
    elif typ == "gate":
      current["gate"] = copy(ev)
    elif typ == "route":
      let target = ev.jget("target").getStr()
      var g = current.jget("graph")
      if g.kind != JObject:
        g = %*{"workflow": "", "route": "", "reason": "", "target": ""}
      g["workflow"] = %ev.jget("workflow").getStr()
      g["route"] = %(if target == "quick_reply": "quick" else: "full")
      g["target"] = %target
      current["graph"] = g
    elif typ == "triage":
      var g = current.jget("graph")
      if g.kind != JObject:
        g = %*{"workflow": "", "route": "", "reason": ""}
      g["reason"] = %ev.jget("reason").getStr()
      current["graph"] = g
    elif typ == "llm":
      current["llm_calls"].add(copy(ev))
    elif typ == "tool":
      current["tools"].add(copy(ev))
    elif typ == "consolidation":
      current["consolidation"] = copy(ev)
    elif typ == "receipt":
      # Spec 011: the receipt the turn already recorded, so the Loop tab
      # draws the same line a reopened thread draws from `meta.receipt`
      # (`render.js` reads `t.receipt`). The trace record wraps the
      # payload in `type` and `ts`, so those two come off and what lands
      # on the turn is the object `receipt.nim` built — its pinned keys,
      # in the builder's order. A turn with no `receipt` event carries NO
      # `receipt` key at all: the footer falls back to seconds,
      # iterations and model, exactly as before.
      if ev.kind == JObject:
        var r = copy(ev)
        r.delete("type")
        r.delete("ts")
        current["receipt"] = r
    elif typ == "turn_end":
      current["reply"] = ev.jget("reply")
      current["iterations"] = ev.jget("iterations")
      turns.add(current)
      current = newJNull()
  if current.kind == JObject:
    # A turn that never ended = the smoking gun for hangs.
    current["reply"] = %"TURN NEVER FINISHED — check for a hang after this point"
    current["unfinished"] = %true
    turns.add(current)
  let (pin, pout) = priceFor(provider, model, providers)
  var latencies: seq[int] = @[]
  var toolCalls = 0
  var toolErrors = 0
  var skips = 0
  var retrieves = 0
  var tin = 0
  var tout = 0
  var totalCost = 0.0
  for t in turns:
    var ti = 0
    var to = 0
    for c in t.jget("llm_calls"):
      ti += safeInt(c.jget("usage").jget("in"))
      to += safeInt(c.jget("usage").jget("out"))
    tin += ti
    tout += to
    # Priced from this turn's own calls, like Python — never a total.
    t["cost"] = %(float(ti) / 1000000.0 * pin +
      float(to) / 1000000.0 * pout)
    totalCost += t["cost"].getFloat()
    let (okStart, startMs) = parseTsMs(t.jget("ts").getStr())
    var endMs: int64 = 0
    var hasEnd = false
    let calls = t.jget("llm_calls")
    if calls.kind == JArray and calls.len > 0:
      let (ok, ms) = parseTsMs(calls[calls.len - 1].jget("ts").getStr())
      if ok:
        endMs = ms
        hasEnd = true
    if okStart and hasEnd:
      let lat = int(endMs - startMs)
      t["latency_ms"] = %lat
      latencies.add(lat)
    else:
      t["latency_ms"] = newJNull()
    for x in t.jget("tools"):
      let output = x.jget("output").getStr()
      x["status"] = %statusOf(output)
      var summary = output.split(". ")[0]
      if summary.len > 120:
        summary = summary[0 ..< 120]
      x["summary"] = %summary
      inc toolCalls
      if x["status"].getStr() == "error":
        inc toolErrors
    let dec = t.jget("gate").jget("decision").getStr()
    if dec == "skip":
      inc skips
    elif dec == "retrieve":
      inc retrieves
  latencies = sorted(latencies)
  var latSum = 0
  for l in latencies:
    latSum += l
  let stats = %*{"turns": turns.len, "tool_calls": toolCalls,
    "tool_errors": toolErrors, "gate_skips": skips,
    "gate_retrieves": retrieves, "tokens_in": tin, "tokens_out": tout,
    "cost": round(totalCost * 10000.0) / 10000.0,
    "latency_avg": (if latencies.len > 0: latSum div latencies.len else: 0),
    "latency_p95": (if latencies.len > 0:
      latencies[min(latencies.len - 1, int(float(latencies.len) * 0.95))]
      else: 0),
    "trace_files": fileCount}
  var served = newJArray()
  var n = 0
  for i in countdown(turns.len - 1, 0):
    if n >= 50:
      break
    served.add(turns[i])
    inc n
  result = (served, stats, agentsSummary(events))

proc skillStatusesFor*(home: string,
                       bundled: seq[string]): seq[SkillStatus] =
  ## One status per on-disk skill: `listDistribSkills` owns discovery
  ## (bundled first, a home skill wins by name) and `installedSkill` owns
  ## the `.so` verdict. `graphSection` and every binder read this one
  ## list, so the inventory the page shows and the one the delegates are
  ## built from cannot disagree.
  for info in listDistribSkills(home, bundled):
    result.add((name: info.name,
      installed: installedSkill(home, info.name)))

proc graphSection*(home: string,
                    plugins: seq[string] = defaultPlugins,
                    agentRoutes: seq[string] = @[]): JsonNode =
  ## Port of the `"graph"` block in Python `collect()`: topologies
  ## straight from the registry (never hand-drawn, so the picture cannot
  ## drift) plus the quick/full/delegated split and the last runs from the trace
  ## events. A page load never builds an agent — this only reads the
  ## trace files, skipping bad lines like every other reader here.
  ##
  ## Triage is bound on every door now, so `enabled` is always true; the
  ## key stays because the page shape reads it. `agentRoutes` is the
  ## runnable roster (the same names the live binder offers as routes):
  ## forwarded to the triage topology so the drawn graph includes
  ## `delegate_agent` exactly when a live turn can reach it.
  var routes: seq[string] = @[]
  var ends: seq[JsonNode] = @[]
  let (events, _) = readTraceEvents(home)
  for ev in events:
    let typ = ev.jget("type").getStr()
    if typ == "route":
      routes.add(ev.jget("target").getStr())
    elif typ == "graph_end":
      ends.add(ev)
  var quick = 0
  var full = 0
  var delegated = 0
  for t in routes:
    if t == "quick_reply":
      inc quick
    elif t == "full_agent":
      inc full
    elif t == "delegate_agent":
      inc delegated
  var runs = newJArray()
  # The last few completed runs, newest first: Overview needs this
  # because triage runs itself on every message while gather runs when
  # asked, so "which chart is relevant" is a question only the trace
  # can answer.
  let start = if ends.len > 8: ends.len - 8 else: 0
  for i in countdown(ends.len - 1, start):
    if i < 0:
      break
    let e = ends[i]
    var path = e.jget("path")
    if path.kind != JArray:
      path = newJArray()
    let ms = e.jget("ms")
    let steps = e.jget("steps")
    runs.add(%*{"workflow": e.jget("workflow").getStr(),
                 "ms": (if ms.kind == JInt: ms else: newJNull()),
                 "at": e.jget("ts").getStr(),
                 "steps": (if steps.kind == JInt: steps else: newJNull()),
                 "path": path,
                 "error": e.jget("error")})
  # Slice A inventory: what graphs and plugins exist, beside the
  # workflows above. Read-only and additive: the workflows array keeps
  # the exact shape it had, so a page that never reads `inventory`
  # sees no change.
  var skillStates = skillStatusesFor(home, bundledSkillDirs())
  var invArr = newJArray()
  for e in inventoryEntries(workflowNames(), skillStates):
    invArr.add(e)
  result = %*{"enabled": true,
               "workflows": enabledWorkflows(plugins, agentRoutes),
               "inventory": invArr,
               "runs": runs,
               "stats": {"quick": quick, "full": full,
                         "delegated": delegated}}

proc parseCursor*(raw: string): (bool, int) =
  ## Port of the `cursor` query parse: an optional `-`, then digits only.
  ## Anything else is "no cursor", like Python's `... else None`. (Python
  ## would 500 on `"--1"` via `int()`; the port treats it as absent —
  ## a poll cursor is never worth a traceback.)
  if raw.len == 0:
    return (false, 0)
  var i = 0
  if raw[0] == '-':
    i = 1
  if i >= raw.len:
    return (false, 0)
  for c in raw[i .. ^1]:
    if c notin {'0' .. '9'}:
      return (false, 0)
  try:
    return (true, parseInt(raw))
  except ValueError:
    return (false, 0)

proc eventsSince*(home: string, cursor: int, hasCursor: bool,
                  today = ""): JsonNode =
  ## Port of `events_since`: new trace events past `cursor` (a line count
  ## into today's trace file, so every gateway's appends light the same
  ## live diagram). No cursor — or one outside `0..len` — returns just
  ## the current tail position so the browser starts fresh instead of
  ## replaying history. Bad JSON lines are skipped, like Python.
  let path = tracePath(home, today)
  if not fileExists(path):
    return %*{"events": [], "cursor": 0}
  var lines: seq[string] = @[]
  try:
    lines = readFile(path).splitLines()
  except IOError as exc:
    return %*{"events": [], "cursor": 0, "error": exc.msg}
  var events: seq[JsonNode] = @[]
  for line in lines:
    if line.strip().len == 0:
      continue
    try:
      events.add(parseJson(line))
    except JsonParsingError:
      continue
  if not hasCursor or cursor < 0 or cursor > events.len:
    return %*{"events": newJArray(), "cursor": events.len}
  var tail = newJArray()
  for ev in events[cursor .. ^1]:
    tail.add(ev)
  return %*{"events": tail, "cursor": events.len}

proc catalogSettingsOf*(d: DashboardDeps): CatalogSettings =
  ## The `Settings` fields `list_models` reads, mirrored out of the deps.
  CatalogSettings(home: d.home, provider: d.provider, model: d.model,
    smallModel: d.smallModel, baseUrl: d.baseUrl, apiKey: d.apiKey)

proc settingsInfo*(d: DashboardDeps): JsonNode =
  ## Port of `settings_api.settings_info`, as the subset this port owns:
  ## provider/model resolution, key presence (last-4 never leaves the
  ## machine — only the set flag), the curated pin shortlist with each
  ## provider's default first, disabled providers, the visible provider
  ## names the Models page's add row browses, and the two toggles.
  ## Display-only extras (typesafe key, pi presence, provider labels)
  ## stay out: only what the Settings page reads is served.
  let (model, smallModel) = modelsFor(d.provider, d.model, d.smallModel,
    d.providers)
  var pinned = newJArray()
  var seen: seq[string] = @[]
  for spec in pinnedSpecs(d.home, d.providers):
    let idx = spec.find(':')
    if idx < 0 or idx + 1 >= spec.len:
      continue
    let p = spec[0 ..< idx]
    let first = p notin seen
    if first:
      seen.add(p)
    pinned.add(%*{"provider": p, "model": spec[idx + 1 .. ^1],
                   "default": first})
  var disabled = newJArray()
  for part in d.env.getOrDefault("WAKU_DISABLED_PROVIDERS", "").split(','):
    if part.strip().len > 0:
      disabled.add(%part.strip())
  # Names only, exactly like Python's `settings_api` (`[{"name": name} for
  # name in PROVIDERS if is_visible()]`). The Models page builds its add-row
  # provider `<select>` from this list and then fetches THAT provider's
  # catalog, so without it the one control that reaches another provider's
  # models renders empty and the page can only show the current one.
  var providerNames = newJArray()
  for name in visibleNames(d.providers):
    providerNames.add(%*{"name": name})
  %*{
    "provider": d.provider,
    "model": model,
    "small_model": smallModel,
    "base_url": d.baseUrl,
    "custom_key_set": d.apiKey.len > 0,
    "disabled_providers": disabled,
    "pinned": pinned,
    "providers": providerNames,
    "typesafe_key_set": d.env.getOrDefault("TYPESAFE_API_KEY", "").strip().len > 0,
    "experimental": d.env.getOrDefault("WAKU_EXPERIMENTAL", "") in
      ["1", "true", "yes"],
  }

proc sessionIdleMinutes*(env: Table[string, string]): int =
  ## The dashboard-thread freshness window (`WAKU_SESSION_IDLE_MINUTES`,
  ## 60 like Python): resume the most recent dashboard thread only while
  ## it is still fresh, else mint a new dated one.
  let raw = env.getOrDefault("WAKU_SESSION_IDLE_MINUTES", "").strip()
  if raw.len > 0:
    try:
      return parseInt(raw)
    except ValueError:
      discard
  60

proc factsFor*(d: DashboardDeps, db: DbConn): StoreChoice =
  ## The store this page load reads and writes, and which backend it is.
  ##
  ## Built per request because the dashboard opens one connection per call
  ## (like Python's per-`collect()` connect) and the sqlite adapter closes
  ## over that connection. A hosted store is therefore a fresh client per
  ## request, which costs nothing here: the dashboard only lists, updates
  ## and deletes, and the one thing a hosted client carries between calls —
  ## mem0's pending `event_id` — belongs to `settle`, which the memory arena
  ## asks of its own long-lived store. (Zep carries nothing between calls:
  ## every `add` waits on its own episode before it returns.)
  # `FactStore` is a plain object, so there is no `isNil`: a filled record
  # is recognised by one of its functions, which is the same test the
  # conformance suite uses to catch a backend that forgot a method.
  if d.facts.list != nil:
    return (store: d.facts, name: "injected")
  var s = defaultSettings()
  s.home = d.home
  s.provider = d.provider
  s.model = d.model
  s.smallModel = d.smallModel
  s.semanticStore = envOrDefault("WAKU_SEMANTIC_STORE", "sqlite")
  s.mem0UserId = envOrDefault("MEM0_USER_ID", "waku")
  s.zepUserId = envOrDefault("ZEP_USER_ID", "waku")
  factStoreFor(s, db)

proc episodesFor*(d: DashboardDeps, db: DbConn): EpisodeChoice =
  ## The episode store this page load reads, and which backend it is. Same
  ## per-request shape as `factsFor`; unlike facts there is no injected
  ## seam (no test or route injects episodes), so the env always decides.
  var s = defaultSettings()
  s.home = d.home
  s.episodicStore = envOrDefault("WAKU_EPISODIC_STORE", "sqlite")
  s.obsidianVault = envOrDefault("WAKU_OBSIDIAN_VAULT", "")
  episodeStoreFor(s, db)

proc stateRows*(home: string, facts: FactStore, episodes: EpisodeStore,
               episodesSource = "sqlite"): JsonNode =
  ## Everything in Python `collect()` that reads state.db and the home
  ## files: facts, sqlite episodes, calendar, outbox, SOUL, chat counters
  ## and rows, sessions, db introspection. One open connection per call
  ## (like Python's per-`collect()` connect); a page load never builds
  ## an agent.
  proc rowStr(row: Row, i: int): string =
    ## `db_connector` hands every column back as text; nullable columns
    ## arrive empty, like Python's `None` renders in these read-only rows.
    if i < row.len: row[i] else: ""
  let db = connectDb(home)
  # Through the contract, so the memory page shows the same facts a turn
  # would retrieve — which is the whole point of having a store. The id is
  # the opaque string the contract defines, so a hosted store's UUID renders
  # here and round-trips through the JS that posts it back.
  var listed = newJArray()
  for fact in facts.list(200):
    listed.add(%*{"id": fact.id, "subject": fact.subject,
                  "content": fact.content, "source": fact.source,
                  "created_at": fact.createdAt})
  # Episodes through the contract too, so the memory page shows the same
  # events a turn would retrieve. The id is the opaque string the contract
  # defines (sqlite's counter, a vault path on obsidian) and round-trips
  # through the JS that posts it back verbatim.
  var episodeRows = newJArray()
  for e in episodes.list(200):
    episodeRows.add(%*{"id": e.id, "happened_at": e.happenedAt,
                     "summary": e.summary})
  var calendar = newJArray()
  for row in db.getAllRows(sql("SELECT title, start, \"end\", attendees, " &
      "created_at FROM calendar_events ORDER BY start")):
    calendar.add(%*{"title": rowStr(row, 0), "start": rowStr(row, 1),
                     "end": rowStr(row, 2), "attendees": rowStr(row, 3),
                     "created_at": rowStr(row, 4)})
  let chatPending = parseInt(db.getRow(sql("SELECT COUNT(*) FROM chat_log " &
    "WHERE consolidated=0"))[0])
  var chatLog = newJArray()
  for row in db.getAllRows(sql("SELECT role, content, consolidated, " &
      "source, session_id, created_at FROM chat_log " &
      "ORDER BY id DESC LIMIT 80")):
    chatLog.add(%*{"role": rowStr(row, 0), "content": rowStr(row, 1),
                    "consolidated": parseInt(rowStr(row, 2)),
                    "source": rowStr(row, 3), "session_id": rowStr(row, 4),
                    "created_at": rowStr(row, 5)})
  var chatRev = newJArray()
  for i in countdown(chatLog.len - 1, 0):
    chatRev.add(chatLog[i])
  var sessions = newJArray()
  for g in db.getAllRows(sql("SELECT session_id, COUNT(*) AS messages, " &
      "MAX(created_at) AS last_at FROM chat_log GROUP BY session_id " &
      "ORDER BY last_at DESC")):
    let sid = rowStr(g, 0)
    let first = db.getRow(sql("SELECT content FROM chat_log WHERE " &
      "session_id=? AND role='user' ORDER BY id LIMIT 1"), sid)
    let last = db.getRow(sql("SELECT role, content FROM chat_log WHERE " &
      "session_id=? ORDER BY id DESC LIMIT 1"), sid)
    var sources = newJArray()
    for r in db.getAllRows(sql("SELECT DISTINCT source FROM chat_log " &
        "WHERE session_id=?"), sid):
      sources.add(%rowStr(r, 0))
    let lastRole = if last.len > 0: last[0] else: ""
    let lastContent = if last.len > 1: last[1] else: ""
    let preview = (if lastRole == "user": "you: " else: "waku: ") &
      lastContent[0 ..< min(80, lastContent.len)]
    let firstContent = if first.len > 0: first[0] else: ""
    sessions.add(%*{"id": sid,
      "title": (if firstContent.len > 0:
        firstContent[0 ..< min(60, firstContent.len)] else: "(empty)"),
      "last": preview, "sources": sources,
      "messages": parseInt(rowStr(g, 1)), "last_at": rowStr(g, 2)})
  var tables = newJArray()
  for name in ["calendar_events", "facts", "episodes", "chat_log"]:
    var cols: seq[string] = @[]
    var types = newJObject()
    for col in db.getAllRows(sql("PRAGMA table_info(" & name & ")")):
      cols.add(col[1])
      types[col[1]] = %col[2]
    let count = parseInt(db.getRow(sql("SELECT COUNT(*) FROM " & name))[0])
    var sample = newJArray()
    for row in db.getAllRows(sql("SELECT * FROM " & name &
        " ORDER BY rowid DESC LIMIT 200")):
      var obj = newJObject()
      for i, c in cols:
        let v = rowStr(row, i)
        let t = types[c].getStr().toUpperAscii()
        if t.contains("INT"):
          try:
            obj[c] = %parseInt(v)
          except ValueError:
            obj[c] = %v
        elif t in ["REAL", "FLOAT", "DOUBLE", "NUMERIC"]:
          try:
            obj[c] = %parseFloat(v)
          except ValueError:
            obj[c] = %v
        else:
          obj[c] = %v
      sample.add(obj)
    tables.add(%*{"name": name, "columns": cols, "types": types,
                   "count": count, "sample": sample})
  var allTables: seq[string] = @[]
  for row in db.getAllRows(sql("SELECT name FROM sqlite_master WHERE " &
      "type='table' ORDER BY name")):
    allTables.add(row[0])
  var fts = newJArray()
  for t in allTables:
    if t.endsWith("_fts"):
      fts.add(%t)
  var allJ = newJArray()
  for t in allTables:
    allJ.add(%t)
  let dbPath = absolutePath(home / "state.db")
  var dbSize = 0
  try:
    dbSize = int(getFileSize(dbPath))
  except OSError:
    discard
  db.close()
  var outbox = newJArray()
  let outDir = home / "outbox"
  if dirExists(outDir):
    var names: seq[string] = @[]
    for kind, path in walkDir(outDir):
      if kind == pcFile and path.endsWith(".txt"):
        names.add(path)
    var n = 0
    for path in sorted(names, proc(a, b: string): int = cmp(b, a)):
      if n >= 20:
        break
      var text = ""
      try:
        text = readFile(path)
      except IOError:
        continue
      outbox.add(%*{"name": lastPathPart(path),
                     "text": text[0 ..< min(400, text.len)]})
      inc n
  let soulPath = home / "SOUL.md"
  let soul = if fileExists(soulPath): readFile(soulPath) else: ""
  result = %*{"facts": listed, "episodes": episodeRows,
    "episodes_source": episodesSource, "episodes_error": "",
    "calendar": calendar, "outbox": outbox, "soul": soul,
    "chat_pending": chatPending, "chat_log": chatRev,
    "sessions": sessions,
    "db": {"path": dbPath, "size": dbSize, "tables": tables,
              "fts": fts, "all_tables": allJ}}

proc dashboardSession*(db: DbConn, nowMs: int64,
                        idleMinutes = 60): string =
  ## Port of `resume_or_new_session`: the most recent `source='dashboard'`
  ## thread still fresh (within the idle window) else a new dated one —
  ## without this every restart orphaned the visible chat under an old id.
  ## Match by source, never by id prefix: "+ New chat" mints `s-...` ids.
  let row = db.getRow(sql("SELECT session_id, MAX(created_at) AS last_at " &
    "FROM chat_log WHERE source='dashboard' GROUP BY session_id " &
    "ORDER BY last_at DESC LIMIT 1"))
  if row.len == 2 and row[0].len > 0:
    let (ok, stamp) = parseTsMs(row[1])
    if ok and nowMs - stamp <= idleMinutes.int64 * 60000:
      return row[0]
  return "dashboard-" & format(fromUnix(nowMs div 1000).utc,
    "yyyyMMdd-HHmmss")

proc skillRows*(home: string, bundled: seq[string]): JsonNode =
  ## Port of the `skills` list in Python `collect()`: every loaded skill
  ## with the fields the Skills tab edits (name, description, body, path,
  ## home-relative-or-absolute `rel`, `editable` under `<home>/skills`).
  result = newJArray()
  let homeAbs = absolutePath(home)
  let skillsAbs = homeAbs / "skills" & DirSep
  for info in listDistribSkills(home, bundled):
    var text = ""
    try:
      text = readFile(info.path)
    except IOError:
      continue
    let front = frontmatterOf(text)
    let lines = text.splitLines()
    var body = ""
    var bars = 0
    var k = 0
    for i, line in lines:
      if line.strip() == "---":
        inc bars
        if bars == 2:
          k = i + 1
          break
    if bars == 2:
      body = lines[k .. ^1].join("\n").strip()
    let p = absolutePath(info.path)
    let rel = if p.startsWith(homeAbs & DirSep): p[homeAbs.len + 1 .. ^1]
              else: p
    result.add(%*{"name": info.name,
      "description": frontmatterValue(front, "description"),
      "body": body, "path": info.path, "rel": rel,
      "editable": p.startsWith(skillsAbs)})

proc toolCatalog*(db: DbConn, home: string,
    env: Table[string, string] = initTable[string, string]()): JsonNode =
  ## Port of `tools_info`: the display-only capability catalog — the same
  ## local tools minus anything that would spawn a subprocess or need the
  ## network on a 5-second poll (no MCP servers, no web search: the port
  ## has no search tool yet, so the catalog lists what it can actually
  ## run). No Apple tools and nothing planned, honestly empty.
  ##
  ## Gmail is the one opt-in that appears, and only when `WAKU_GMAIL` turns
  ## it on: the same flags the registry trusts, so the panel and the agent
  ## never disagree about whether mail is a capability of this machine.
  ## Python's display-only path omits them because its catalog prefers the
  ## live agent's registry; the port's panel would otherwise show nothing
  ## after the user flipped the switch.
  const flagship = ["create_event", "list_events", "save_note",
    "send_message"]
  const selfmgmt = ["manage_memory", "update_soul", "create_skill",
    "self_inventory", "run_graph"]
  var mcpNames: seq[string] = @[]
  let mcpPath = home / "mcp.json"
  if fileExists(mcpPath):
    try:
      let doc = parseJson(readFile(mcpPath))
      for s in doc.jget("servers"):
        let n = s.jget("name").getStr()
        mcpNames.add(if n.len > 0: n else: "?")
    except JsonParsingError, IOError:
      discard
  # The catalog renders DESCRIPTORS (name, description, JSON schema), so the
  # store behind `manage_memory` is never called from here: sqlite's is
  # built so the entry exists, and which backend a live agent uses is decided
  # once, in the agent's own registry. Threading a live store through the
  # whole collector would buy nothing and touch every route.
  var tools: seq[Tool] = @[makeCreateEventTool(db, home),
    makeListEventsTool(db, home, liveGoogleFetch), makeSaveNoteTool(db),
    makeSendMessageTool(home), makeUpdateSoulTool(home),
    makeManageMemoryTool(db, sqliteFactStore(db), sqliteEpisodeStore(db)),
    makeCreateSkillTool(home),
    makeSelfInventoryTool(home, Settings()),
    makeRunGraphTool()]
  if env.getOrDefault("WAKU_GMAIL", "") in ["1", "true", "yes"]:
    let sendMail = env.getOrDefault("WAKU_GMAIL_SEND", "") in
      ["1", "true", "yes"]
    # The fetch is never called: the catalog renders descriptors only.
    for t in makeGmailTools(home, liveGmailFetch, sendMail):
      tools.add(t)
  var items: seq[JsonNode] = @[]
  for t in tools:
    var source = "other"
    if t.name in flagship:
      source = "flagship"
    elif t.name in selfmgmt:
      source = "self-management"
    elif mcpNames.anyIt(t.name.startsWith(it & "_")):
      source = "mcp"
    items.add(%*{"name": t.name, "description": t.description,
                  "source": source})
  items.sort(proc(x, y: JsonNode): int =
    let a = x["source"].getStr() & "\x00" & x["name"].getStr()
    let b = y["source"].getStr() & "\x00" & y["name"].getStr()
    cmp(a, b))
  var catalog = newJArray()
  for item in items:
    catalog.add(item)
  var servers = newJArray()
  for n in mcpNames:
    servers.add(%n)
  result = %*{"catalog": catalog,
    "mcp": {"configured": fileExists(mcpPath), "servers": servers,
               "live": false},
    "apple_on": false, "planned": newJArray()}

proc evalSection*(home: string): (JsonNode, JsonNode) =
  ## `(eval_report, eval_history)`: the report file verbatim (null when
  ## absent) plus the last 20 eval runs, newest first, bad lines skipped.
  var report = newJNull()
  let reportPath = home / "eval_report.json"
  if fileExists(reportPath):
    try:
      report = parseJson(readFile(reportPath))
    except JsonParsingError, IOError:
      discard
  var runs: seq[JsonNode] = @[]
  let histPath = home / "eval_runs.jsonl"
  if fileExists(histPath):
    var text = ""
    try:
      text = readFile(histPath)
    except IOError:
      text = ""
    for line in text.splitLines():
      if line.strip().len == 0:
        continue
      try:
        runs.add(parseJson(line))
      except JsonParsingError:
        continue
  var history = newJArray()
  for i in countdown(runs.len - 1, max(0, runs.len - 20)):
    history.add(runs[i])
  result = (report, history)

proc providersSection*(d: DashboardDeps): JsonNode =
  ## Port of `"providers": [asdict(view) for view in list_providers()]`
  ## — the full card rows the Models page and the first-run gate read
  ## (`key`/`name` plus `fields[].configured` for the setup gate,
  ## `last4` for the key form). Secrets never leave as values, only the
  ## configured flag and the last four, like Python. Stored health and
  ## the gateway hook feed the status when present, exactly where
  ## Python reads its health store and gateway provider.
  var health: HealthFn = nil
  if not d.store.isNil:
    let store = d.store
    health = proc(key: string): IntegrationStatus =
      let (found, status) = storedHealth(store, key)
      if found:
        status
      else:
        IntegrationStatus(state: configured,
          message: "configured — not tested yet")
  result = newJArray()
  for view in listProviders(d.providers, d.env, health = health,
      gatewayStatus = d.gatewayStatus):
    var fields = newJArray()
    for f in view.fields:
      var opts = newJArray()
      for o in f.options:
        opts.add(%o)
      var labels = newJArray()
      for o in f.optionLabels:
        labels.add(%o)
      fields.add(%*{"name": f.name, "label": f.label,
                     "kind": $f.kind, "required": f.required,
                     "secret": f.secret, "configured": f.configured,
                     "last4": f.last4, "options": opts,
                     "value": f.value, "help": f.help,
                     "option_labels": labels})
    result.add(%*{"key": view.key, "group": view.group,
                   "name": view.name, "what": view.what,
                   "status": {"state": $view.status.state,
                     "message": view.status.message,
                     "checked_at": (if view.status.checkedAt.len > 0:
                       %view.status.checkedAt else: newJNull())},
                   "fields": fields,
                   "install_command": view.installCommand,
                   "setup_url": view.setupUrl})

proc connectionsSection*(d: DashboardDeps): JsonNode =
  ## Port of `"connections": [asdict(view) for view in list_connections()]`
  ## — the full card rows the Connections tab groups by `group` and opens
  ## modals from (`fields`). Same shape and seams as `providersSection`:
  ## stored health and the gateway hook feed the status when present.
  ## A stub without `group`/`fields` collapses every card into "Tools"
  ## and leaves Channels/Productivity/Memory empty, so the shape is the
  ## contract.
  var health: HealthFn = nil
  if not d.store.isNil:
    let store = d.store
    health = proc(key: string): IntegrationStatus =
      let (found, status) = storedHealth(store, key)
      if found:
        status
      else:
        IntegrationStatus(state: configured,
          message: "configured — not tested yet")
  result = newJArray()
  for view in listConnections(d.providers, d.env, health = health,
      gatewayStatus = d.gatewayStatus):
    var fields = newJArray()
    for f in view.fields:
      var opts = newJArray()
      for o in f.options:
        opts.add(%o)
      var labels = newJArray()
      for o in f.optionLabels:
        labels.add(%o)
      fields.add(%*{"name": f.name, "label": f.label,
                     "kind": $f.kind, "required": f.required,
                     "secret": f.secret, "configured": f.configured,
                     "last4": f.last4, "options": opts,
                     "value": f.value, "help": f.help,
                     "option_labels": labels})
    result.add(%*{"key": view.key, "group": view.group,
                   "name": view.name, "what": view.what,
                   "status": {"state": $view.status.state,
                     "message": view.status.message,
                     "checked_at": (if view.status.checkedAt.len > 0:
                       %view.status.checkedAt else: newJNull())},
                   "fields": fields,
                   "install_command": view.installCommand,
                   "setup_url": view.setupUrl})

proc traceSection*(home: string): JsonNode =
  ## `(wake_scans, trace_tail, trace_file)`: the Ops tab's inline trace —
  ## last raw lines plus the heard-everything scans. `trace_errors` stays
  ## empty: the port has no encoding-error tracking on trace reads (a bad
  ## line is skipped, never diagnosed), so claiming errors would invent
  ## them.
  let (events, files) = readTraceEvents(home)
  var scans = newJArray()
  for ev in events:
    if ev.jget("type").getStr() == "wake_scan":
      scans.add(copy(ev))
  var tail = newJArray()
  for i in countdown(events.len - 1, max(0, events.len - 18)):
    let ev = events[i]
    var detail = ""
    for key in ["user_message", "decision", "tool", "reply"]:
      let v = ev.jget(key).getStr()
      if v.len > 0:
        detail = v
        break
    tail.add(%*{"type": ev.jget("type").getStr(),
                 "ts": ev.jget("ts").getStr(), "detail": detail})
  result = %*{"wake_scans": scans, "trace_tail": tail,
    "trace_errors": newJArray(),
    "trace_file": (if files.len > 0: %lastPathPart(files[^1])
                     else: newJNull())}

var warmedPluginDirs: seq[string] = @[]
  ## Plugin dirs this process has already registered graphs for;
  ## warming is keyed by dir so the 5s `/api/data` poll does not
  ## rebuild plugin describes every cycle (registration itself is
  ## process-global and deduped by path in `loadPluginGraphs`).

proc warmPluginGraphs*(d: DashboardDeps) =
  ## Register the home's plugin graphs without building the agent.
  ## Plugin registration otherwise happens only inside `ensureWaku`
  ## — lazily, on the first chat — so a freshly started dashboard
  ## served only polls by `/api/data` listed no plugin graphs until
  ## somebody chatted. Loading here is registration only
  ## (dlopen + manifest + describe; no node executes), through a
  ## throwaway host table: `ensureWaku` installs the real table
  ## before any turn can run a node, and its own `loadPluginGraphs`
  ## call dedups by path. Fail-open like the loader itself.
  let dir = pluginDir(d.home)
  if dir in warmedPluginDirs:
    return
  warmedPluginDirs.add(dir)
  if not d.box.isNil and d.box.built:
    # The agent already built (a chat beat the first poll): ensureWaku
    # loaded the plugins through the real host table, and installing
    # the warm table here would replace that process-wide scope with an
    # empty registry — ensureWaku never reinstalls it. Registration
    # is already done; leave the scope alone.
    return
  var client: LlmClient
  if not d.box.isNil:
    try:
      var s = d.box.settings
      let key = if d.box.apiKey.len > 0: d.box.apiKey
                else: getEnv("WAKU_API_KEY")
      client = clientFor(s, d.box.providers, key, d.box.dotenvPath)
    except CatchableError:
      discard
  var table = newHostTable(client, ToolRegistry())
  discard loadPluginGraphs(dir, addr table[])

proc statusPayload*(d: DashboardDeps): JsonNode =
  ## The `/api/data` blob: everything the page shows, like Python
  ## `collect()` — identity, spend (Python's `total_*` shape), health,
  ## trace pointer, the `graph` block, `turns` + `stats`, the state.db
  ## rows and db introspection, skills, tools, settings, eval report and
  ## the inline trace sections. See the module docstring for what is
  ## still honestly unwired elsewhere.
  warmPluginGraphs(d)
  let usage = usageSummary(d.home, d.providers)
  var byDay = newJArray()
  for row in usage.byDay:
    byDay.add(row)
  var byProvider = newJArray()
  for row in usage.byProvider:
    byProvider.add(row)
  let conns = connectionsSection(d)
  let tpath = tracePath(d.home, d.today)
  var traceInfo: JsonNode
  if fileExists(tpath):
    var n = 0
    try:
      for line in lines(tpath):
        if line.strip().len > 0:
          inc n
    except IOError:
      discard
    traceInfo = %*{"file": lastPathPart(tpath), "lines": n}
  else:
    traceInfo = %*{"file": "none", "lines": 0}
  let stamp = if d.nowIso.len > 0: d.nowIso
              else: format(now().utc,
                "yyyy-MM-dd'T'HH:mm:ss'+00:00'")
  # The registry enable list: env-read like `loadSettings` (the deps
  # carry no Settings object, only the injected env table). Blank or
  # absent keeps both builtins; unknown names are skipped downstream.
  let graphPlugins = block:
    let parsed = parsePluginList(d.env.getOrDefault("WAKU_PLUGINS", ""))
    if parsed.len == 0: defaultPlugins else: parsed
  # The runnable roster: the same inventory the live binder offers as
  # routes, recomputed per page load so the panel and the topology stub
  # cannot disagree with what the next turn will route.
  let roster = agentRoster(inventoryEntries(workflowNames(),
    skillStatusesFor(d.home, bundledSkillDirs())))
  let (turns, stats, liveAgents) = turnSection(d.home, d.provider, d.model,
    d.providers)
  let agents = mergeLiveAgents(agentsOverview(roster), liveAgents)
  let pageDb = connectDb(d.home)
  let pageStore = factsFor(d, pageDb).store
  let pageEpisodes = episodesFor(d, pageDb)
  let state = stateRows(d.home, pageStore, pageEpisodes.store, pageEpisodes.name)
  pageDb.close()
  let db = connectDb(d.home)
  let idleMin = sessionIdleMinutes(d.env)
  # The consolidation cadence, env-read like `loadSettings` (the deps
  # carry no Settings object, only the injected env table — which also
  # makes it pinnable in tests). Default 6, like Python.
  let consolidateEvery = block:
    let raw = d.env.getOrDefault("WAKU_CONSOLIDATE_EVERY", "").strip()
    var every = 6
    if raw.len > 0:
      try:
        every = parseInt(raw)
      except ValueError:
        discard
    every
  let nowMs = toUnix(getTime()) * 1000
  let currentSession = dashboardSession(db, nowMs, idleMin)
  let tools = toolCatalog(db, d.home, d.env)
  db.close()
  let (evalReport, evalHistory) = evalSection(d.home)
  let traces = traceSection(d.home)
  result = %*{
    "generated_at": stamp,
    "home": absolutePath(d.home),
    "provider": d.provider,
    "model": d.model,
    "usage": {"calls": usage.calls, "total_in": usage.totalIn,
              "total_out": usage.totalOut, "total_cost": usage.totalCost,
              "by_day": byDay, "by_provider": byProvider},
    "connections": conns,
    "mcp_connections": %*[tregCard(d.home)],
    "trace": traceInfo,
    "graph": graphSection(d.home, graphPlugins, roster),
    "turns": turns,
    "overview_mode": %overviewMode(turns),
    "agents": agents,
    "stats": stats,
    "facts": state["facts"],
    "episodes": state["episodes"],
    "episodes_source": state["episodes_source"],
    "episodes_error": state["episodes_error"],
    "calendar": state["calendar"],
    "outbox": state["outbox"],
    "soul": state["soul"],
    "chat_pending": state["chat_pending"],
    "chat_log": state["chat_log"],
    "sessions": state["sessions"],
    "current_session": currentSession,
    "consolidate_every": consolidateEvery,
    "db": state["db"],
    "skills": skillRows(d.home, bundledSkillDirs()),
    "tools": tools,
    "settings": settingsInfo(d),
    "eval_report": evalReport,
    "eval_history": evalHistory,
    "wake_scans": traces["wake_scans"],
    "trace_tail": traces["trace_tail"],
    "trace_errors": traces["trace_errors"],
    "trace_file": traces["trace_file"],
    "providers": providersSection(d),
    "key_locations": modelKeyLocations(getCurrentDir(), d.env,
      getHomeDir(), startupEnvNames, d.providers),
  }
