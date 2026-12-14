## Dashboard backend — units 8a (GET reads) + 8b (POST mutations, SSE,
## reveal, server loop) of the Nim port.
##
## Port target: `waku/ops/dashboard.py` `Handler.do_GET` (8a: `/api/data`
## as a bounded status document, NOT the full `collect()` blob,
## `/api/models`, `/api/events`, statics + index fallback) plus the 8b
## slice of `Handler.do_POST`: `/api/chat`, `/api/memory`, `/api/settings`,
## `/api/query`, `/api/session`, `/api/pin`, `/api/connections`,
## `/api/connections/test`, `/api/providers`, `/api/reveal` (a GET in
## Python — a side effect, so it landed here rather than in 8a) and
## `/api/voice`, the SSE streams (`/api/chat/stream`, `/api/graph/stream`)
## and the server loop (port walk, gateway lifecycle, accept loop).
##
## Unit 8c owns the compare arena through `arena.nim` (the store, the
## reprice-at-read scoreboard, the race/judge seams): GET
## `/api/compare/history` plus POST `clear` / `regrade` / `delete_run` /
## `compare/stream`. Unit 8d owns the memory + judgment arenas through
## `memory_arena.nim` (the scorer, the fixture discovery, the hosted
## seams, the judgment board): GET `/api/judgment-arena`,
## `/api/memory-arena`, `/api/memory-arena/stores` plus POST
## `/api/judgment-arena/key`, `/api/memory-arena/clean` and both arena
## streams. Unknown API paths 404; nothing renders the SPA shell as data.
##
## Like 8a, every handler stays pure dispatch over injected deps: the
## agent turn, the graph runner, the transcriber, the editor open, the
## connection probes and the socket loop all arrive as seams (the 5d2
## pattern — no process-global mutable state, so tests stay 100% offline
## with stub fns like phase 3e's stub `FetchFn`).
##
## Two divergences from Python, both documented in the phase task file:
##
## - `/api/data` is a STATUS SUBSET (generated_at, home, provider, model,
##   usage, trace pointer), not `collect()`. The full blob
##   (turns from traces, db introspection, skills, graph topologies, eval
##   report) is most of dashboard.py and lands across the remaining 8x
##   units; the route contract pins PATHS, not payload keys, so the
##   subset keeps `test_route_contract.py` green. `connections` is NOT
##   part of the subset: it carries the full card views (`group`, `fields`
##   included), exactly like Python's `collect()`, because the Connections
##   tab groups by them.
## - Response bodies render with stdlib `$` (compact JSON) instead of
##   Python's `json.dumps` spaced separators. Files the dashboard READS
##   (usage.jsonl, chat meta) keep `jsonDumps` parity; HTTP bodies are
##   parsed by the browser, so byte shape is not a contract.
## - `bindHost` does not print the off-loopback warning (a side effect);
##   the caller prints it. `dashboardPort` falls back to 7777 on a
##   non-numeric env value where Python would raise — startup must not
##   crash on a typo.
## - `/` and `/static/...` answer from the compile-time embed of
##   `data/static/` when `DashboardDeps.staticDir` is `""`, which is
##   what `findStaticDir` returns for a binary with no checkout beside it.
##   A configured `staticDir` still wins and still reads the disk, so
##   frontend edits in a checkout need no rebuild and the Python
##   behaviour is unchanged there. The embed is what makes the shipped
##   binary a single file (see the embed section below).

import std/httpclient
import std/json
import std/math
import std/monotimes
import std/nativesockets
import std/net
import std/os
import std/osproc
import std/strutils
import std/syncio
import std/tables
import std/times

import db_connector/db_sqlite

import ./app
import ./apple
import ./episodes
import ./arena
import ./arena_live
import ./catalog
import ./cli
import ./client
import ./commands
import ./aggregate
import ./connect
import ./config
import ./db
import ./delegate
import ./workers
import ./discord
import ./experimental
import ./factstore
import ./gather
import ./gateway
import ./github
import ./gitlab
import ./http
import ./integrations
import ./observability
import ./observe
import ./mcp
import ./memory_admin
import ./judgment_cases
import ./memory_arena
import ./memory_live
import ./providers
import ./registry
from ./graph/registry import enabledWorkflows, defaultPlugins, parsePluginList,
  pluginGraph, pluginGraphNames, registerPluginGraph, workflowNames
from ./graph/inventory import inventoryEntries, SkillStatus
import ./graph/hostfns
import ./graph/plugins
from ./graph/engine import runGraph, describe
import ./schedule
import ./search
import ./rungraph
import ./session
import ./supervisor
import ./skills except FetchFn
import ./telegram
import ./tools
from ./trace import compose, tracerEvent
import ./triage
import ./turn_evals
import ./voiceio
import ./whatsapp
import ./wire
import ./ws
import ./dashboard/deps
import ./dashboard/static_embed
import ./dashboard/skills as dashSkills
import ./dashboard/status

export catalog.FetchFn
## The SSE event type lives in `arena.nim` so the race pipeline shares it.
export arena.SseEmit
export deps
export static_embed
export dashSkills
export status

const
  defaultHost* = "127.0.0.1"
    ## Loopback unless told otherwise — the dashboard has no auth.
  defaultPort* = 7777

  pythonPinnedGet* = [
    "/api/data",
    "/api/session",
    "/api/models",
    "/api/events",
    "/api/reveal",
    "/api/compare/history",
    "/static/",
    "/embed/chat",
    "/api/observability",
    "/api/judgment-arena",
    "/api/memory-arena",
    "/api/memory-arena/stores",
  ]
    ## Mirror of the `pinned_get` contract in `data/dashboard_routes.json`
    ## both the route-contract eval and the hosted policy table read from. 8a serves a SUBSET of these
    ## paths and must never serve anything outside this list: a new path
    ## here is a contract change (same commit updates the eval + policy).

  portOnlyPostRoutes*: seq[string] = @[]
    ## POST paths this port serves that the `pinned_post` contract does
    ## not name YET, each one a documented divergence rather than a
    ## drift. Empty since the origin/main sync: the rebase landed
    ## `waku/ops/turn_evals.py` and its pin, so `/api/turn-evals/judge`
    ## moved into `pythonPinnedPost` and this list emptied — the
    ## divergence the port carried closed.
    ##
    ## `pythonPinnedGet`/`pythonPinnedPost` stay an EXACT mirror of the
    ## contract in `data/dashboard_routes.json` (a test enforces it); this list is what keeps a
    ## served route from being invisible. A route here is a deliberate
    ## gap: it must never hold one the contract already pins, and
    ## the hosted route-contract eval cannot see it (no policy entry
    ## exists to check). Two tests pin both halves of that sentence.

  pythonPinnedPost* = [
    "/api/chat",
    "/api/memory",
    "/api/settings",
    "/api/query",
    "/api/session",
    "/api/pin",
    "/api/connections",
    "/api/connections/test",
    "/api/providers",
    "/api/compare/clear",
    "/api/compare/regrade",
    "/api/compare/delete_run",
    "/api/turn-evals/judge",
    "/api/chat/stream",
    "/api/compare/stream",
    "/api/voice",
    "/api/graph/stream",
    "/api/judgment-arena/key",
    "/api/judgment-arena/stream",
    "/api/memory-arena/clean",
    "/api/memory-arena/stream",
  ]
    ## Mirror of the `pinned_post` contract in `data/dashboard_routes.json`
    ## (`POST_ROUTES` + `STREAM_ROUTES` + the judgment/memory-arena exact checks). 8b serves
    ## a SUBSET; the arena entries stay honest 501s until 8c/8d.

  portOnlyGetRoutes*: seq[string] = @["/api/ws"]
    ## GET paths this port serves that the `pinned_get` contract does not
    ## name YET, each one a documented divergence rather than a drift.
    ## `/api/ws` is the one deliberate entry: the port-only
    ## WebSocket push channel (see the server-loop section). The
    ## pinned set scans the Python dashboard only, so it cannot see
    ## this route; where the hosted loop or a proxy does not serve
    ## the upgrade, the dashboard client falls back to the pinned
    ## polling routes.
    ##
    ## `pythonPinnedGet`/`pythonPinnedPost` stay an EXACT mirror of the
    ## contract in `data/dashboard_routes.json` (a test enforces it); this list is what keeps a
    ## served route from being invisible. A route here is a deliberate
    ## gap: it must never hold one the contract already pins, and
    ## the hosted route-contract eval cannot see it in the pinned
    ## set either -- `hosted/core/policy.py` blocks it explicitly,
    ## because the gateway has no WebSocket upgrade path to forward.
    ## Two tests pin both halves of that sentence.

proc readGetRoutes*(): seq[string] =
  ## The served GET API surface (8a reads + the 8b `reveal` side effect +
  ## the 8c compare history + the 8d arena GETs + the hosted-front-door
  ## session reads + the port-only divergences). Each MUST be in
  ## `pythonPinnedGet` or in `portOnlyGetRoutes` (there is a test).
  ## Static paths (`/`, `/static/`, `/embed/chat`) are served too but
  ## walk the checkout, not this list — like Python's trailing `else`.
  @["/api/data", "/api/session", "/api/models", "/api/events",
    "/api/reveal", "/api/compare/history", "/api/judgment-arena",
    "/api/memory-arena", "/api/memory-arena/stores"] &
    @portOnlyGetRoutes

proc readPostRoutes*(): seq[string] =
  ## The served POST API surface (8b routes + the 8c compare trio + the
  ## 8d key/clean + the port-only divergences; streams dispatch
  ## separately via `handleStream`). Each MUST be in `pythonPinnedPost`
  ## or in `portOnlyPostRoutes` (there is a test).
  @["/api/chat", "/api/memory", "/api/settings", "/api/query",
    "/api/session", "/api/pin", "/api/connections",
    "/api/connections/test", "/api/providers", "/api/voice",
    "/api/compare/clear", "/api/compare/regrade",
    "/api/compare/delete_run", "/api/judgment-arena/key",
    "/api/memory-arena/clean"] &
    @portOnlyPostRoutes

proc urlDecode*(s: string): string =
  ## Minimal `%XX`/`+` decoding for dashboard query strings (provider
  ## names and integer cursors never need more, and this stays stdlib).
  result = ""
  var i = 0
  while i < s.len:
    if s[i] == '%' and i + 2 < s.len:
      try:
        result.add(chr(fromHex[int](s[i + 1 .. i + 2])))
        i += 3
        continue
      except ValueError:
        discard
    result.add(if s[i] == '+': ' ' else: s[i])
    inc i

proc splitTarget*(target: string): (string, Table[string, string]) =
  ## `"/api/events?cursor=12"` → `(path, {cursor: "12"})`. No query →
  ## an empty table, like `parse_qs` on a bare path.
  let q = target.find('?')
  if q < 0:
    return (target, initTable[string, string]())
  var query = initTable[string, string]()
  for pair in target[q + 1 .. ^1].split('&'):
    let eq = pair.find('=')
    if eq < 0:
      query[urlDecode(pair)] = ""
    else:
      query[urlDecode(pair[0 ..< eq])] = urlDecode(pair[eq + 1 .. ^1])
  return (target[0 ..< q], query)

# `/api/reveal`: open a path under WAKU_HOME in the user's editor.

proc findEditor*(env: Table[string, string],
                 probe: RevealProbeFn): string =
  ## Port of `_editor_cmd`: `$WAKU_EDITOR`, then cursor, then code. A
  ## custom editor must both be set AND resolve on PATH, like Python's
  ## `custom and shutil.which(custom)`.
  let isThere: RevealProbeFn =
    if probe.isNil:
      proc(name: string): bool = findExe(name).len > 0
    else:
      probe
  let custom = env.getOrDefault("WAKU_EDITOR", "").strip()
  if custom.len > 0 and isThere(custom):
    return custom
  for cli in ["cursor", "code"]:
    if isThere(cli):
      return cli
  ""

proc defaultEditorOpen*(argv: seq[string]) =
  ## The real `subprocess.run(check=False)`: wait for the editor/reveal
  ## command like Python does (`code`/`cursor`/`open` detach at once, so
  ## the wait is short in practice).
  discard execProcess(argv[0], args = argv[1 .. ^1],
    options = {poUsePath})

proc revealTarget*(home, rel: string, env: Table[string, string],
                   hostOs: string, probe: RevealProbeFn,
                   open: RevealOpenFn): JsonNode =
  ## Port of `reveal_path`: confine to WAKU_HOME (outside is an error,
  ## never a read), then open in the editor for files (sqlite never —
  ## editors choke on it) or reveal via the OS. Off macOS without an
  ## editor the path itself is the answer, like Python.
  let root = absolutePath(home)
  let want = if rel.len > 0: rel else: "."
  let target = absolutePath(if want.isAbsolute: want else: root / want)
  if target != root and not target.startsWith(root & DirSep):
    return %*{"error": "path is outside the .waku home"}
  if not fileExists(target) and not dirExists(target):
    return %*{"error": "not found: " & target}
  let opener = if open.isNil: defaultEditorOpen else: open
  let editor = findEditor(env, probe)
  if editor.len > 0 and fileExists(target) and
      splitFile(target).ext != ".db":
    try:
      opener(@[editor, target])
    except CatchableError as exc:
      return %*{"error": errorText(exc)}
    return %*{"ok": true, "opened_in": editor, "path": target}
  if hostOs != "macosx":
    return %*{"error": "no editor found and reveal is macOS-only — the path is " &
      target}
  try:
    if fileExists(target):
      opener(@["open", "-R", target])
    else:
      opener(@["open", target])
  except CatchableError as exc:
    return %*{"error": errorText(exc)}
  %*{"ok": true, "revealed": target}

# ---------------------------------------------------------------------------
proc sessionAction*(d: DashboardDeps, payload: JsonNode): JsonNode
proc embedPage*(staticDir, theme: string): (bool, string)
  ## Forward declarations: both are defined below beside their
  ## siblings (`sessionAction` with the POST mutations, `embedPage`
  ## with the static servers), but `handleGet` answers their routes.

proc checkoutRoot*(staticDir: string): string =
  ## The repository root beside a checkout, or "" for a bare binary
  ## (no `evals/` anywhere): what the observability payload counts the
  ## eval suites from. Measured from the static dir exactly like
  ## `memoryExampleFor`, so one checkout layout answers both — the
  ## assets sit two levels under the root, in `data/static`.
  let root = if staticDir.len > 0: staticDir else: "."
  let cand = normalizedPath(root / ".." / "..")
  if dirExists(cand / "evals"): cand else: ""

proc observabilityPayload*(d: DashboardDeps, window: string): JsonNode =
  ## `GET /api/observability` (spec 012): the Observability page's turns,
  ## tools, memory, spend and evals, read from this home's traces and
  ## ledger ONLY — no agent, no network, nothing outside `WAKU_HOME`
  ## except counting the eval suites in a checkout. An unknown window
  ## falls back to `7d` inside the payload, like Python's `payload`.
  ## `nowMs` is injectable so a pin can date a crafted trace; 0 means
  ## now. See `portOnlyGetRoutes` for why this path is a declared port
  ## divergence.
  let nowMs = if d.nowMs > 0: d.nowMs else: int64(getTime().toUnix) * 1000
  observability.payload(d.home, d.provider, d.model, window, nowMs,
    mcpServerNames(d.home), checkoutRoot(d.staticDir), hosted = false,
    releaseFile = "", judgeModel = d.smallModel, generatedAt = d.nowIso)

proc turnJudge*(d: DashboardDeps, payload: JsonNode): JsonNode =
  ## `POST /api/turn-evals/judge {turn_id}` (spec 015): ask the small
  ## model of the provider in use whether one stored turn's reply answers
  ## its question and stays grounded in its tool outputs. The turn is read
  ## from this home's own traces, so a request cannot supply text to
  ## judge. Answers `{"score"}` or `{"error"}`; never a 500. A declared
  ## port divergence, not a Python route — see `portOnlyPostRoutes`.
  if d.turnJudgeFn.isNil:
    return %*{"error": "no judge backend is wired in the Nim port — " &
      "the small-model call behind \"Judge this turn\" is not connected " &
      "in this process"}
  let turnId = payload.jget("turn_id").getStr()
  try:
    let (events, _, _) = observability.readEvents(d.home)
    let grouped = observability.groupTurns(events)
    let (turn, judged) = turn_evals.findTurn(%grouped, %events, turnId)
    let at = if d.nowIso.len > 0: d.nowIso else: turn_evals.nowIso()
    # `small_model or model`, like Python's `judge_client`: a home with no
    # small model still judges, with the model every turn already uses.
    let model = if d.smallModel.len > 0: d.smallModel else: d.model
    let score = turn_evals.judgeTurn(d.home, turn, judged, d.turnJudgeFn,
      model, d.provider, at)
    return %*{"score": score}
  except CatchableError as exc:
    return %*{"error": exc.msg}

proc handleGet*(d: DashboardDeps, target: string): (int, string, string) =
  ## Pure GET dispatch. Returns `(status, contentType, body)`; the HTTP
  ## layer adds framing (Content-Length, no-cache on statics, SSE for
  ## the streaming units). Unknown non-API paths fall back to the SPA
  ## index, exactly like Python's trailing `else`.
  let (path, query) = splitTarget(target)
  if path == "/api/data":
    return (200, "application/json", $statusPayload(d))
  if path == "/api/models":
    let only = query.getOrDefault("provider", "")
    return (200, "application/json",
      $listModels(catalogSettingsOf(d), d.providers, d.fetch, only))
  if path == "/api/events":
    let (has, cursor) = parseCursor(query.getOrDefault("cursor", ""))
    return (200, "application/json",
      $eventsSince(d.home, cursor, has, d.today))
  if path == "/api/reveal":
    # A GET in Python (and a side effect, so it landed in 8b, not 8a):
    # open a path under WAKU_HOME in the user's editor.
    let host = if d.hostOs.len > 0: d.hostOs else: hostOS
    return (200, "application/json", $revealTarget(d.home,
      query.getOrDefault("path", ""), d.env, host, d.revealProbe,
      d.revealOpen))
  if path == "/api/observability":
    # Spec 012: the Observability page's turns, tools, memory, spend and
    # evals, read from this home's traces and ledger only. An unknown
    # window falls back to `7d`. A declared port divergence, not a
    # Python route — see `portOnlyGetRoutes`.
    return (200, "application/json",
      $observabilityPayload(d, query.getOrDefault("window", "7d")))
  if path == "/" or path == "/index.html":
    return serveIndex(d.staticDir)
  if path.startsWith("/static/"):
    return serveStatic(d.staticDir, path)
  if path == "/api/compare/history":
    # The 8c scoreboard: repriced history + aggregate over the arena's own
    # log (never state.db), via the `arena.nim` store.
    return (200, "application/json",
      $historyResponse(loadRuns(d.home), d.providers))
  if path == "/api/judgment-arena":
    # The 8d picker: suites with their questions (the teaching content,
    # never the labels), every contestant with its readiness reason,
    # and the board of past races.
    return (200, "application/json", $ %*{"suites": d.judgmentSuites,
      "contestants": judgmentContestants(d.env, d.providers),
      "runs": loadJudgmentRuns(d.home)})
  if path == "/api/memory-arena":
    # The bake-off fixture, so the Arena's Memory tab shows WHAT is
    # asked before any of it runs. No example on disk answers
    # `available: false` instead of 500ing — the wheel shape, like Python.
    try:
      let files = probeFiles(d.memoryExample, d.home,
        d.env.getOrDefault("WAKU_MEMORY_PROBES", "").strip())
      let sets = probeSets(files)
      let wanted = query.getOrDefault("probes", "").strip()
      let (found, _, fpath) = resolveTrack(wanted, sets, "")
      let fx = loadFixture(if found: fpath else: d.memoryExample,
        d.memoryExample)
      var payload = fx
      payload["available"] = %true
      payload["backends"] = %availableBackends(d.providers, d.env)
      payload["sets"] = sets
      payload["chosen"] = %(if found: wanted else: "")
      payload["models"] = arenaModels(
        pinnedSpecs(d.home, d.providers), d.providers)
      return (200, "application/json", $payload)
    except CatchableError:
      return (200, "application/json", $ %*{"available": false})
  if path == "/api/memory-arena/stores":
    # What each configured store holds right now. On demand only — every
    # hosted backend here is a live round trip, and a dashboard that
    # bills you for leaving a tab open is not one to ship.
    try:
      let files = probeFiles(d.memoryExample, d.home,
        d.env.getOrDefault("WAKU_MEMORY_PROBES", "").strip())
      let sets = probeSets(files)
      let wanted = query.getOrDefault("probes", "").strip()
      let (found, hitTrack, fpath) = resolveTrack(wanted, sets,
        query.getOrDefault("track", "").strip())
      var fx = newJNull()
      if found:
        fx = loadFixture(fpath, d.memoryExample)
      let only = query.getOrDefault("store", "").strip()
      return (200, "application/json", $storeContents(d.providers,
        d.env, hitTrack, query.getOrDefault("model", "").strip(),
        fx, only, (if only.len > 0: 500 else: 8), d.home,
        d.hostedListFn))
    except CatchableError as exc:
      return (200, "application/json", $ %*[{"store": "?",
        "error": $exc.name & ": " & exc.msg}])
  if path == "/api/session":
    # The two reads of chat history for the hosted front door (spec
    # 007 D): ?action=list, history&id or state. Writes (new, switch)
    # stay POST-only — anything else answers the reads-only error.
    let action = query.getOrDefault("action", "").strip()
    if action in ["list", "history", "state"]:
      return (200, "application/json", $sessionAction(d,
        %*{"action": action, "id": query.getOrDefault("id", "")}))
    return (200, "application/json", $(%*{"error": "GET /api/session " &
      "reads only: action=list, history or state"}))
  if path.startsWith("/api/"):
    # Safety net, not a state: every pinned GET is served above, so this
    # fires only for a path added to `pythonPinnedGet` without its route
    # (the pin comparing the two sets names it). Never the SPA shell as
    # data — the browser must not mistake it for an answer.
    if path in pythonPinnedGet:
      return (501, "application/json",
        $ %*{"error": "not yet implemented in the Nim port: " & path})
    return (404, "application/json", $ %*{"error": "unknown api path"})
  if path == "/embed/chat":
    # The chat column alone for waku.one to frame (spec 008): the page
    # posts outward only to the origins stamped into it, and `?theme=`
    # paints first paint. No-cache like Python — the console must see
    # edits, and the HTTP layer owns that header.
    let (found, page) = embedPage(d.staticDir,
      query.getOrDefault("theme", "").strip())
    if not found:
      return (404, "text/plain", "not found")
    return (200, "text/html; charset=utf-8", page)
  return serveIndex(d.staticDir)

proc bindHost*(env: Table[string, string]): string =
  ## Port of `bind_host()` minus the warning print: loopback unless
  ## `WAKU_DASHBOARD_HOST` says otherwise (the caller warns — the
  ## dashboard has no auth and the SQL console runs arbitrary SQL).
  result = env.getOrDefault("WAKU_DASHBOARD_HOST", "").strip()
  if result.len == 0:
    return defaultHost
  return result

proc dashboardPort*(env: Table[string, string]): int =
  ## Port precedence: `WAKU_DASHBOARD_PORT`, then the conventional
  ## `PORT` (deploy platforms and IDE preview panes), then 7777.
  ## The walk past a busy port is `pickPort` below.
  for name in ["WAKU_DASHBOARD_PORT", "PORT"]:
    let raw = env.getOrDefault(name, "").strip()
    if raw.len == 0:
      continue
    try:
      return parseInt(raw)
    except ValueError:
      return defaultPort
  return defaultPort

# ---------------------------------------------------------------------------
# Unit 8b: POST mutations, SSE streams, reveal, server loop.
#
# Error shape follows Python throughout: handled routes always answer 200
# with either the payload or `{"error": ...}` (Python's `do_POST` wraps
# the router in try/except and `_send`s 200 — the browser shows the
# error). Only the transport-level cases differ: unknown POST path → 404,
# broken JSON body → 400, pinned-but-later arena POST → 501.

proc sseFrame*(kind: string, ev: JsonNode): string =
  ## One SSE frame: `data: {"kind": kind, ...ev}\n\n`, exactly like
  ## Python's `f"data: {json.dumps({'kind': kind, **ev})}\n\n"` — `kind`
  ## first, the event's own fields over it (so an event `kind` wins,
  ## mirroring the `{**{'kind': kind}, **ev}` merge order).
  var obj = newJObject()
  obj["kind"] = %kind
  if ev.kind == JObject:
    for k, v in ev:
      obj[k] = v
  "data: " & $obj & "\n\n"

proc writeDotenvKey*(path, name, value: string) =
  ## Minimal dotenv set: rewrite the `NAME=` line in place, append when
  ## missing, keep every other byte. Same shape as the 5d2 writer (plain
  ## `KEY=VALUE` lines, no quoting — toggle values are `"1"`/`""`).
  ## An empty path skips disk (tests + in-memory callers).
  if path.len == 0:
    return
  var lines: seq[string] = @[]
  if fileExists(path):
    lines = readFile(path).split('\n')
    if lines.len > 0 and lines[^1] == "":
      discard lines.pop()
  var seen = false
  var kept: seq[string] = @[]
  for line in lines:
    let eq = line.find('=')
    let key = if eq > 0: line[0 ..< eq].strip() else: ""
    if key == name:
      if not seen:
        seen = true
        kept.add(name & "=" & value)
      continue
    kept.add(line)
  if not seen:
    kept.add(name & "=" & value)
  let parent = parentDir(path)
  if parent.len > 0:
    createDir(parent)
  var text = kept.join("\n")
  if kept.len > 0:
    text.add("\n")
  writeFile(path, text)

proc applySettings*(d: var DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of `settings_api.apply_settings`: the experimental toggle.
  ## Absent means don't touch; `""` means switch off (`if toggle:`
  ## would miss that). Connection fields and provider changes live in
  ## integrations, like Python.
  if payload.hasKey("episodic_store"):
    return %*{"error": "episodic_store is managed in Connections"}
  for (field, envName) in [("experimental", "WAKU_EXPERIMENTAL")]:
    if payload.hasKey(field):
      let value = if jsonBool(payload[field]): "1" else: ""
      writeDotenvKey(d.dotenvPath, envName, value)
      d.env[envName] = value
  result = %*{"ok": true}
  for k, v in settingsInfo(d):
    result[k] = v

proc pinAction*(d: DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of `settings_api.pin_action`: pin / unpin / make-default on the
  ## curated `provider:model` shortlist. `default` moves the spec to the
  ## front of its provider's group (the group's first pin is its default).
  let provider = jsonStr(payload.jget("provider"))
  let model = jsonStr(payload.jget("model"))
  if provider.len == 0 or model.len == 0:
    return %*{"error": "provider and model required"}
  let action = jsonStr(payload.jget("action"))
  let spec = provider & ":" & model
  var specs: seq[string] = @[]
  for s in pinnedSpecs(d.home, d.providers):
    if s != spec:
      specs.add(s)
  if action == "pin":
    specs.add(spec)
  elif action == "default":
    var idx = specs.len
    for i, s in specs:
      let cut = s.find(':')
      if cut >= 0 and s[0 ..< cut] == provider:
        idx = i
        break
    specs.insert(spec, idx)
  elif action != "unpin":
    return %*{"error": "unknown action " & action}
  savePinned(d.home, specs)
  result = %*{"ok": true}
  for k, v in settingsInfo(d):
    result[k] = v

proc memoryAction*(d: DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of `memory_action`: SOUL.md + SKILL.md writes plus sqlite
  ## fact/episode CRUD against the same state.db the agent uses.
  ## `save_skill` admits SKILL.md files under `home/skills` only (Python
  ## also admits the bundled repo skills — read-only here, since the port
  ## ships one binary); the Notion episode path stays an honest error.
  ## The two `skill_graph_*` actions ride this dispatcher for the same
  ## reason `save_skill` does: authoring a skill lives on this route, so
  ## the served POST surface does not grow a second one.
  let action = jsonStr(payload.jget("action"))
  if action == "save_soul":
    let text = jsonStr(payload.jget("content")).strip()
    if text.len == 0:
      return %*{"error": "SOUL cannot be empty"}
    createDir(d.home)
    writeFile(d.home / "SOUL.md", text & "\n")
    return %*{"ok": true}
  if action == "save_skill":
    let text = jsonStr(payload.jget("content")).strip()
    let dest = absolutePath(jsonStr(payload.jget("path")))
    let skillsRoot = absolutePath(d.home) / "skills"
    if lastPathPart(dest) != "SKILL.md" or
        not dest.startsWith(skillsRoot & DirSep):
      return %*{"error": "can only edit SKILL.md files inside the skills folders"}
    if not validSkillDoc(text):
      return %*{"error": "invalid SKILL.md — needs a name and description in the frontmatter"}
    createDir(parentDir(dest))
    writeFile(dest, text.strip() & "\n")
    return %*{"ok": true}
  if action == "skill_graph_propose":
    return skillGraphPropose(d, payload)
  if action == "skill_graph_approve":
    return skillGraphApprove(d, payload)
  if action == "skill_fork":
    let res = forkBundledSkill(d.home, bundledSkillDirs(),
      jsonStr(payload.jget("skill")).strip())
    if not res.ok:
      return %*{"ok": false, "error": res.error}
    return %*{"ok": true, "path": res.path}
  if action == "delete_episode" and
      d.env.getOrDefault("WAKU_EPISODIC_STORE", "") == "notion":
    return %*{"error": "notion episodes are not supported in the Nim port"}
  # Episode ids are opaque strings (sqlite's counter, a vault path on
  # obsidian) and travel verbatim — parsing one as an integer is what used
  # to make a non-sqlite store unusable from this page.
  let factId = rawId(payload)
  let db = connectDb(d.home)
  try:
    let facts = factsFor(d, db).store
    let episodes = episodesFor(d, db).store
    if action == "update_fact":
      # An empty subject means "leave it alone" (Python's `subject or
      # None`); the store's adapter is where each backend absorbs it.
      return %*{"ok": facts.update(factId, jsonStr(payload.jget("content")),
                                   jsonStr(payload.jget("subject")))}
    if action == "delete_fact":
      return %*{"ok": facts.delete(factId)}
    if action == "delete_episode":
      return %*{"ok": episodes.delete(factId)}
    return %*{"error": "unknown action " & action}
  finally:
    db.close()

proc runQuery*(home: string, payload: JsonNode): JsonNode =
  ## Port of `run_query`: the read-only SQL console. Single SELECT/WITH
  ## only, one statement (no semicolons past the trailing ones), 200 rows.
  ## Python additionally opens state.db `mode=ro`; the port opens it
  ## normally but no write statement can reach the engine — the grammar
  ## gate above admits no writes — so the read-only shape holds.
  var sqlText = jsonStr(payload.jget("sql")).strip()
  while sqlText.endsWith(";"):
    sqlText = sqlText[0 ..< ^1].strip()
  if sqlText.len == 0:
    return %*{"error": "Type a SELECT query."}
  let low = sqlText.toLowerAscii()
  if not (low.startsWith("select") or low.startsWith("with")):
    return %*{"error": "Only SELECT (or WITH … SELECT) queries are allowed."}
  if ";" in sqlText:
    return %*{"error": "One statement at a time (no semicolons)."}
  let db = connectDb(home)
  try:
    var cols: DbColumns
    var data = newJArray()
    var n = 0
    for row in db.instantRows(cols, sql(sqlText)):
      if n >= 200:
        break
      var r = newJArray()
      for i in 0 ..< row.len.int:
        r.add(%row[i.int32])
      data.add(r)
      inc n
    var names = newJArray()
    for c in cols:
      names.add(%c.name)
    return %*{"columns": names, "rows": data}
  except CatchableError as exc:
    return %*{"error": exc.msg}
  finally:
    db.close()

proc historyRow(r: Row): JsonNode =
  ## One chat_log row as the dock's card: role + content + meta (null
  ## when missing or broken, like Python's `if r["meta"] else None`).
  var meta: JsonNode = newJNull()
  if r[2].len > 0:
    try:
      meta = parseJson(r[2])
    except JsonParsingError:
      discard
  %*{"role": r[0], "content": r[1], "meta": meta}

proc threadHistory*(home, sid: string): JsonNode =
  ## Port of `_thread_history`: role + content + per-turn meta for one
  ## thread (`__all__` reads the whole cross-thread timeline, newest 200
  ## flipped back to chronological like Python's `[::-1]`).
  let db = connectDb(home)
  try:
    result = newJArray()
    if sid == "__all__":
      let rows = db.getAllRows(sql"SELECT role, content, meta FROM chat_log ORDER BY id DESC LIMIT 200")
      for i in countdown(rows.high, 0):
        result.add(historyRow(rows[i]))
    else:
      let rows = db.getAllRows(sql"SELECT role, content, meta FROM chat_log WHERE session_id=? ORDER BY id",
        sid)
      for r in rows:
        result.add(historyRow(r))
    return result
  finally:
    db.close()

proc conversationList*(db: DbConn): JsonNode =
  ## Port of `session_list` in `waku/ops/dashboard.py`: one row per
  ## conversation (id, first-user-message title, message count, newest
  ## first) for the history picker and the GET `/api/session` reads.
  ## Sessions are just a label on `chat_log` rows — no new storage.
  proc cell(row: Row, i: int): string =
    if i < row.len: row[i] else: ""
  result = newJArray()
  for g in db.getAllRows(sql("SELECT session_id, COUNT(*) AS messages, " &
      "MAX(created_at) AS last_at FROM chat_log GROUP BY session_id " &
      "ORDER BY last_at DESC")):
    let sid = cell(g, 0)
    let first = db.getRow(sql("SELECT content FROM chat_log WHERE " &
      "session_id=? AND role='user' ORDER BY id LIMIT 1"), sid)
    let title = if first.len > 0: first[0].splitWhitespace().join(" ")
      else: ""
    result.add(%*{"id": sid, "title": title,
      "messages": parseInt(cell(g, 1)), "last_at": cell(g, 2)})

const embedOrigins* = ["https://www.waku.one", "https://waku.one",
  "https://dev.waku.one"]
    ## Who may frame `/embed/chat`. Port of Python's `EMBED_ORIGINS`:
    ## locally nothing sends the gateway's `X-Waku-Embed-Origins` header
    ## and Python defaults to exactly these three, so the binary serves
    ## the same default. The gateway-carried header stays Python-only —
    ## `handleGet` answers from deps, never from request headers.

proc embedPage*(staticDir, theme: string): (bool, string) =
  ## The framed chat column (`static/embed.html`, spec 008) with the
  ## embed origins stamped in and `?theme=light|dark` painted on `<html>`
  ## before first paint. From the checkout when one is configured, else
  ## from the compile-time embed; a missing page 404s like `serveIndex`.
  var page = ""
  if staticDir.len == 0:
    let (embedded, body) = embeddedAsset("embed.html")
    if not embedded:
      return (false, "")
    page = body
  else:
    let target = staticDir / "embed.html"
    if not fileExists(target):
      return (false, "")
    page = readFile(target)
  let attr = if theme in ["light", "dark"]: " data-theme=\"" &
      theme & "\"" else: ""
  return (true, page.replace("@@EMBED_ORIGINS@@",
    embedOrigins.join(" ")).replace("<html@@THEME@@>",
    "<html" & attr & ">"))

proc sessionAction*(d: DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of `session_action`. `history` is a direct db read (safe to
  ## poll live — it never touches the agent). `new`/`switch` mutate the
  ## live session, so they delegate to the injected `sessionFn` (the
  ## browser-agent lock pattern as a seam); without one, `new` still
  ## mints a dated thread and `switch` loads its history read-only.
  let action = jsonStr(payload.jget("action"))
  if action == "list":
    let dbL = connectDb(d.home)
    let conv = conversationList(dbL)
    let cur = dashboardSession(dbL, toUnix(getTime()) * 1000,
      sessionIdleMinutes(d.env))
    dbL.close()
    return %*{"ok": true, "conversations": conv, "current": cur}
  if action == "state":
    let dbS = connectDb(d.home)
    let conv = conversationList(dbS)
    let cur = dashboardSession(dbS, toUnix(getTime()) * 1000,
      sessionIdleMinutes(d.env))
    dbS.close()
    let info = settingsInfo(d)
    return %*{"ok": true, "sessions": conv, "current_session": cur,
      "settings": {"provider": info["provider"],
        "model": info["model"], "small_model": info["small_model"],
        "pinned": info["pinned"],
        "disabled_providers": info["disabled_providers"]}}
  if action == "history":
    let sid = jsonStr(payload.jget("id"))
    let sidOr = if sid.len > 0: sid else: "default"
    return %*{"ok": true, "session_id": sidOr,
                "history": threadHistory(d.home, sidOr)}
  if action == "new" or action == "switch":
    if not d.sessionFn.isNil:
      return d.sessionFn(payload)
    if action == "new":
      let sid = "s-" & format(now(), "yyyyMMdd-HHmmss")
      return %*{"ok": true, "session_id": sid, "history": newJArray()}
    let sid = jsonStr(payload.jget("id"))
    let sidOr = if sid.len > 0: sid else: "default"
    return %*{"ok": true, "session_id": sidOr,
                "history": threadHistory(d.home, sidOr)}
  return %*{"error": "unknown action " & action}

proc viewToJson*(view: IntegrationView): JsonNode =
  ## `asdict(view)` for the connections/providers answers. Views already
  ## mask secrets (last4 + flags, never values), so this is safe to send.
  var fields = newJArray()
  for f in view.fields:
    var opts = newJArray()
    for o in f.options:
      opts.add(%o)
    fields.add(%*{"name": f.name, "label": f.label, "kind": $f.kind,
      "required": f.required, "secret": f.secret,
      "configured": f.configured, "last4": f.last4, "options": opts,
      "value": f.value, "help": f.help,
      "option_labels": f.optionLabels})
  %*{"key": view.key, "group": view.group, "name": view.name,
     "what": view.what,
     "status": %*{"state": $view.status.state,
                     "message": view.status.message,
                     "checked_at": (if view.status.checkedAt.len > 0:
                       %view.status.checkedAt else: newJNull())},
     "fields": fields, "install_command": view.installCommand,
     "setup_url": view.setupUrl}

proc ensureStore(d: var DashboardDeps) =
  ## The health store, created per home on first use — the lazy global
  ## folded into the deps object, so parallel tests never share state.
  if d.store.isNil:
    d.store = newHealthStore(d.home)

proc hostOf(d: DashboardDeps): string =
  if d.hostOs.len > 0: d.hostOs else: hostOS

proc connectionsApply*(d: var DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of the `/api/connections` branch: `apply_integration` with the
  ## 5d2 seams. (Python also busts the Notion cache here — the port
  ## caches no Notion client, so there is nothing to invalidate.)
  let key = jsonStr(payload.jget("key"))
  var values = initTable[string, string]()
  let vnode = payload.jget("values")
  if vnode.kind == JObject:
    for k, v in vnode:
      values[k] = if v.kind == JString: v.getStr() else: $v
  var clear: seq[string] = @[]
  let cnode = payload.jget("clear")
  if cnode.kind == JArray:
    for item in cnode:
      clear.add(jsonStr(item))
  let force = jsonBool(payload.jget("force"))
  ensureStore(d)
  let res = applyIntegration(key, values, d.providers, d.env, d.store,
    d.dotenvPath, d.probes, clear, force, hostOf(d), d.rebuild,
    d.gatewayReload, d.gatewayStatus)
  if not res.ok:
    return %*{"ok": false, "error": res.error, "can_force": res.canForce}
  %*{"ok": true, "view": viewToJson(res.view)}

proc connectionsTest*(d: var DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of the `/api/connections/test` branch: `test_integration`
  ## against the injected probes. An unknown key raises `ValueError` in
  ## the seam — surfaced as JSON, like Python's router try/except.
  ensureStore(d)
  try:
    return viewToJson(testIntegration(jsonStr(payload.jget("key")),
      d.providers, d.env, d.store, d.probes, hostOf(d), d.gatewayStatus))
  except CatchableError as exc:
    return %*{"error": exc.msg}

proc providersApply*(d: var DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of the `/api/providers` branch: availability toggles go to
  ## `apply_provider_disabled`, everything else to `apply_provider`. The
  ## live agent is NOT rebuilt here (`agentActive` stays false): the
  ## dotenv + env update applies to the next turn's client build, the
  ## same restart-applies shape as the settings toggles.
  ensureStore(d)
  var onlyToggle = payload.hasKey("disabled")
  if payload.kind == JObject:
    for k, _ in payload.pairs:
      if k != "provider" and k != "disabled":
        onlyToggle = false
  if onlyToggle:
    let res = applyProviderDisabled(jsonStr(payload.jget("provider")),
      d.providers, d.env, d.store, d.dotenvPath,
      jsonBool(payload.jget("disabled")), hostOf(d), d.gatewayStatus)
    if not res.ok:
      return %*{"ok": false, "error": res.error}
    return %*{"ok": true, "view": viewToJson(res.view)}
  let res = applyProvider(jsonStr(payload.jget("provider")), d.providers,
    d.env, d.store, d.dotenvPath, d.home, d.providerProbe,
    jsonStr(payload.jget("key")), jsonStr(payload.jget("model")),
    jsonStr(payload.jget("small_model")), jsonStr(payload.jget("base_url")),
    jsonStr(payload.jget("custom_key")), jsonBool(payload.jget("force")),
    (if payload.hasKey("activate"): jsonBool(payload.jget("activate"))
     else: true))
  if not res.ok:
    let outp = %*{"ok": false, "error": res.error}
    if res.canForce:
      outp["can_force"] = %res.canForce
    return outp
  %*{"ok": true, "view": viewToJson(res.view)}

proc chatTurn*(d: DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of the `/api/chat` branch: one turn via the injected `chatFn`
  ## (which drives the same stream accumulator as the SSE door, so the
  ## two can never disagree — the `chat`/`chat_stream` share from Python).
  let message = jsonStr(payload.jget("message")).strip()
  if message.len == 0:
    return %*{"error": "empty message"}
  if d.chatFn.isNil:
    return %*{"error": "chat is not wired in this dashboard build"}
  try:
    return d.chatFn(message)
  except CatchableError as exc:
    return %*{"error": errorText(exc)}

proc streamChat*(d: DashboardDeps, message: string,
                 emitFrame: proc(frame: string) {.closure.}) =
  ## Port of the `/api/chat/stream` branch: harness events as SSE frames
  ## while the turn runs, a terminal `done` at the end, and a terminal
  ## `done` error when the turn raises (never a 500).
  proc emit(kind: string, ev: JsonNode) =
    emitFrame(sseFrame(kind, ev))
  if message.strip().len == 0:
    emit("done", %*{"error": "empty message"})
    return
  if d.chatStreamFn.isNil:
    emit("done",
      %*{"error": "chat streaming is not wired in this dashboard build"})
    return
  try:
    d.chatStreamFn(message.strip(), emit)
  except CatchableError as exc:
    emit("done", %*{"error": errorText(exc)})

proc streamGraph*(d: DashboardDeps, payload: JsonNode,
                   emitFrame: proc(frame: string) {.closure.}) =
  ## Port of `graph_stream`: node events as SSE, then done. Without a
  ## wired runner every workflow is unknown (the runner table arrives
  ## with the commands port) — reported as a done error like Python.
  proc emit(kind: string, ev: JsonNode) =
    emitFrame(sseFrame(kind, ev))
  let name = jsonStr(payload.jget("workflow")).strip()
  if d.graphStreamFn.isNil:
    emit("done", %*{"error": "unknown workflow '" & name & "'"})
    return
  try:
    d.graphStreamFn(payload, emit)
  except CatchableError as exc:
    emit("done", %*{"error": errorText(exc)})

proc streamCompare*(d: DashboardDeps, payload: JsonNode,
                     emitFrame: proc(frame: string) {.closure.}) =
  ## Port of the `/api/compare/stream` branch: the 8c race as SSE frames
  ## while the models run, a terminal `done` at the end, and a terminal
  ## `done` error when the race raises (never a 500). The clock override
  ## keeps stubbed races deterministic in tests.
  proc emit(kind: string, ev: JsonNode) =
    emitFrame(sseFrame(kind, ev))
  let ts = if d.nowIso.len > 0: d.nowIso else: ""
  try:
    compareStreamRun(d.home, payload, d.providers, d.raceFn, d.judgeFn,
      judgeDisplayName(payload, d.env), ts, emit)
  except CatchableError as exc:
    emit("done", %*{"error": errorText(exc)})

proc streamJudgment*(d: DashboardDeps, payload: JsonNode,
                      emitFrame: proc(frame: string) {.closure.}) =
  ## Port of the `/api/judgment-arena/stream` branch: every judge over
  ## the same cases through the same policy, answers as they land.
  proc emit(kind: string, ev: JsonNode) =
    emitFrame(sseFrame(kind, ev))
  var specs: seq[string] = @[]
  let raw = payload.jget("specs")
  if raw.kind == JArray:
    for item in raw:
      if item.kind == JString and item.getStr().strip().len > 0:
        specs.add(item.getStr())
  try:
    judgmentRace(jsonStr(payload.jget("suite")).strip(), specs,
      d.judgmentSuites, d.judgmentRaceFn, emit)
  except CatchableError as exc:
    emit("done", %*{"error": errorText(exc)})

proc streamMemory*(d: DashboardDeps, payload: JsonNode,
                    emitFrame: proc(frame: string) {.closure.}) =
  ## Port of the `/api/memory-arena/stream` branch: the same agent on
  ## the same model, only the semantic store changing. The chosen file
  ## must be one this server offered — a browser-supplied path never
  ## reaches the filesystem.
  proc emit(kind: string, ev: JsonNode) =
    emitFrame(sseFrame(kind, ev))
  try:
    let files = probeFiles(d.memoryExample, d.home,
      d.env.getOrDefault("WAKU_MEMORY_PROBES", "").strip())
    let sets = probeSets(files)
    let wanted = jsonStr(payload.jget("probes")).strip()
    let trackParam = jsonStr(payload.jget("track")).strip()
    let (found, track, fpath) = resolveTrack(wanted, sets,
      if trackParam.len > 0: trackParam else: "example")
    var fx = newJNull()
    if found:
      fx = loadFixture(fpath, d.memoryExample)
    var backs: seq[string] = @[]
    let raw = payload.jget("backends")
    if raw.kind == JArray:
      for item in raw:
        if item.kind == JString and item.getStr().strip().len > 0:
          backs.add(item.getStr())
    memoryRace(backs, track, jsonStr(payload.jget("model")).strip(),
      jsonBool(payload.jget("seed_only")), fx, d.memoryRunFn, emit)
  except CatchableError as exc:
    emit("done", %*{"error": errorText(exc)})

proc handleStream*(d: var DashboardDeps, target, body: string,
                   emitFrame: proc(frame: string) {.closure.}): bool =
  ## SSE dispatch. True when `target` is a stream route (frames were — or
  ## will be — emitted); false for everything else, which belongs to
  ## `handlePost`. An unwired arena runner emits one terminal done-error
  ## frame: the SSE shape of the honest 501.
  if target == "/api/chat/stream":
    var payload: JsonNode
    try:
      payload = parseJson(if body.len > 0: body else: "{}")
    except JsonParsingError as exc:
      emitFrame(sseFrame("done",
        %*{"error": "invalid JSON: " & exc.msg}))
      return true
    streamChat(d, jsonStr(payload.jget("message")), emitFrame)
    return true
  if target == "/api/graph/stream":
    var payload: JsonNode
    try:
      payload = parseJson(if body.len > 0: body else: "{}")
    except JsonParsingError as exc:
      emitFrame(sseFrame("done",
        %*{"error": "invalid JSON: " & exc.msg}))
      return true
    streamGraph(d, payload, emitFrame)
    return true
  if target == "/api/compare/stream":
    var payload: JsonNode
    try:
      payload = parseJson(if body.len > 0: body else: "{}")
    except JsonParsingError as exc:
      emitFrame(sseFrame("done",
        %*{"error": "invalid JSON: " & exc.msg}))
      return true
    streamCompare(d, payload, emitFrame)
    return true
  if target == "/api/judgment-arena/stream":
    var payload: JsonNode
    try:
      payload = parseJson(if body.len > 0: body else: "{}")
    except JsonParsingError as exc:
      emitFrame(sseFrame("done",
        %*{"error": "invalid JSON: " & exc.msg}))
      return true
    streamJudgment(d, payload, emitFrame)
    return true
  if target == "/api/memory-arena/stream":
    var payload: JsonNode
    try:
      payload = parseJson(if body.len > 0: body else: "{}")
    except JsonParsingError as exc:
      emitFrame(sseFrame("done",
        %*{"error": "invalid JSON: " & exc.msg}))
      return true
    streamMemory(d, payload, emitFrame)
    return true
  return false

proc handlePost*(d: var DashboardDeps, target,
                 body: string): (int, string, string) =
  ## POST dispatch. Returns `(status, contentType, body)`; handled routes
  ## answer 200 with the payload or a JSON error (never a 500). `/api/voice`
  ## takes a raw audio blob, not JSON, so it branches before the parse.
  if target == "/api/voice":
    if d.voiceFn.isNil:
      return (200, "application/json", $ %*{"error":
        "voice isn't installed in the Nim port — no local speech-to-text backend is wired"})
    try:
      return (200, "application/json", $d.voiceFn(body))
    except CatchableError as exc:
      return (200, "application/json", $ %*{"error": errorText(exc)})
  var payload: JsonNode
  try:
    payload = parseJson(if body.len > 0: body else: "{}")
  except JsonParsingError as exc:
    return (400, "application/json",
      $ %*{"error": "invalid JSON: " & exc.msg})
  if payload.kind != JObject:
    return (400, "application/json",
      $ %*{"error": "invalid JSON: expected an object"})
  try:
    if target == "/api/chat":
      return (200, "application/json", $chatTurn(d, payload))
    if target == "/api/memory":
      return (200, "application/json", $memoryAction(d, payload))
    if target == "/api/settings":
      return (200, "application/json", $applySettings(d, payload))
    if target == "/api/query":
      return (200, "application/json", $runQuery(d.home, payload))
    if target == "/api/session":
      return (200, "application/json", $sessionAction(d, payload))
    if target == "/api/pin":
      return (200, "application/json", $pinAction(d, payload))
    if target == "/api/connections":
      return (200, "application/json", $connectionsApply(d, payload))
    if target == "/api/connections/test":
      return (200, "application/json", $connectionsTest(d, payload))
    if target == "/api/providers":
      return (200, "application/json", $providersApply(d, payload))
    if target == "/api/compare/clear":
      return (200, "application/json", $compareClear(d.home))
    if target == "/api/compare/regrade":
      return (200, "application/json",
        $compareRegrade(d.home, payload, d.providers, d.judgeFn))
    if target == "/api/compare/delete_run":
      return (200, "application/json",
        $compareDeleteRun(d.home, jsonStr(payload.jget("ts")),
          d.providers))
    if target == "/api/turn-evals/judge":
      return (200, "application/json", $turnJudge(d, payload))
    if target == "/api/judgment-arena/key":
      # Jev is not a chat provider so it skips the provider list, but it
      # still needs a key — written to the user's own `.env`, never sent
      # anywhere but api.typesafe.ai, never logged.
      let key = jsonStr(payload.jget("key")).strip()
      let err = checkJudgmentKey(key)
      if err.len > 0:
        return (200, "application/json", $ %*{"error": err})
      writeDotenvKey(d.dotenvPath, "TYPESAFE_API_KEY", key)
      d.env["TYPESAFE_API_KEY"] = key
      let where = if d.dotenvPath.len > 0: d.dotenvPath else: ".env"
      return (200, "application/json",
        $ %*{"ok": true, "ready": true, "where": where})
    if target == "/api/memory-arena/clean":
      # Deletes only what a race wrote (see `cleanStores`): the same
      # probe-set validation as the race, so a browser-supplied path
      # never reaches the filesystem. Never 500s (the 8b error shape).
      try:
        let files = probeFiles(d.memoryExample, d.home,
          d.env.getOrDefault("WAKU_MEMORY_PROBES", "").strip())
        let sets = probeSets(files)
        let wanted = jsonStr(payload.jget("probes")).strip()
        let (found, track, fpath) = resolveTrack(wanted, sets,
          jsonStr(payload.jget("track")))
        var fx = newJNull()
        if found:
          fx = loadFixture(fpath, d.memoryExample)
        return (200, "application/json", $cleanStores(
          arenaBaseDir(d.home), track,
          jsonStr(payload.jget("model")).strip(), trackSeed(fx, track),
          d.hostedWipeFn))
      except CatchableError as exc:
        return (200, "application/json",
          $ %*{"error": $exc.name & ": " & exc.msg})
  except CatchableError as exc:
    return (200, "application/json", $ %*{"error": errorText(exc)})
  return (404, "application/json", $ %*{"error": "unknown api path"})

# ---------------------------------------------------------------------------
# Server loop: port walk, gateway lifecycle, accept loop.
#
# Single-threaded by design (see the divergence in the phase task file):
# one local user, and turns already serialize behind the chat seam, so a
# streaming turn briefly queues the polls behind it — the same posture as
# the single-threaded gateways. Threaded accept is a follow-up, not a
# silent behaviour change. The WebSocket push loop rides the idle wait:
# `defaultServe` selects over the listener with a short timeout and
# ticks push clients between accepts — still one thread, still one
# request at a time.

proc pickPort*(base: int, taken: PortTakenFn): int =
  ## Walk `base .. base+9` past busy ports, like Python's `main` loop.
  ## All ten busy raises with Python's message (en dash included).
  for port in base ..< base + 10:
    if not taken(port):
      return port
  raise newException(CatchableError,
    "no free port in " & $base & "–" & $(base + 9))

proc defaultPortTaken*(port: int, host = "127.0.0.1"): bool =
  ## True while something answers on `host:port`: a throwaway bind that
  ## closes at once. Loopback only, never egress.
  var sock = newSocket()
  try:
    sock.bindAddr(Port(port), host)
    sock.close()
    return false
  except OSError:
    return true

proc isStreamTarget*(target: string): bool =
  ## POST paths answered as `text/event-stream` (8b live + 8c/8d 501s).
  target in ["/api/chat/stream", "/api/graph/stream",
    "/api/compare/stream", "/api/judgment-arena/stream",
    "/api/memory-arena/stream"]

proc sendResponse(client: Socket, status: int, ctype, body: string) =
  ## Minimal HTTP/1.1 response, always `Connection: close` — no
  ## keep-alive, no chunking, so framing is one Content-Length.
  let reason =
    if status == 200: "OK"
    elif status == 400: "Bad Request"
    elif status == 403: "Forbidden"
    elif status == 404: "Not Found"
    elif status == 501: "Not Implemented"
    else: "OK"
  client.send("HTTP/1.1 " & $status & " " & reason & "\r\n" &
    "Content-Type: " & ctype & "\r\n" &
    "Content-Length: " & $body.len & "\r\n" &
    "Connection: close\r\n\r\n" & body)

proc nowMonoMs*(): int64 =
  ## Monotonic milliseconds: the push loop's clock (cadences and the
  ## reap window), never wall time a trace could disagree with.
  getMonoTime().ticks div 1_000_000

proc wsIsUpgradeAttempt*(headers: Table[string, string]): bool =
  ## True when the request asks for the WebSocket upgrade at all
  ## (`Upgrade: websocket`), whatever else it carries. Callers that
  ## pass `allowWs = false` refuse even attempts; the serving loops
  ## validate via `wsUpgradeKey` before registering anything.
  "websocket" in headers.getOrDefault("upgrade", "").toLowerAscii()

proc wsUpgradeKey*(headers: Table[string, string]): string =
  ## The `Sec-WebSocket-Key` of a valid upgrade, else `""`. Valid:
  ## Upgrade websocket, Connection carrying the upgrade token, a
  ## key, version 13 when sent, and an Origin (when a browser
  ## sends one) naming this very host — a cross-origin page must
  ## not ride this unauthenticated loopback channel to read trace
  ## events. A client with no Origin (non-browser) is allowed.
  if not wsIsUpgradeAttempt(headers):
    return ""
  if "upgrade" notin headers.getOrDefault("connection", "").toLowerAscii():
    return ""
  let version = headers.getOrDefault("sec-websocket-version", "")
  if version.len > 0 and version != "13":
    return ""
  let key = headers.getOrDefault("sec-websocket-key", "")
  if key.len == 0:
    return ""
  let origin = headers.getOrDefault("origin", "")
  if origin.len > 0:
    var originHost = origin
    for scheme in ["https://", "http://"]:
      if originHost.startsWith(scheme):
        originHost = originHost[scheme.len ..< originHost.len]
        break
    let slash = originHost.find('/')
    if slash >= 0:
      originHost = originHost[0 ..< slash]
    if originHost.toLowerAscii() !=
        headers.getOrDefault("host", "").toLowerAscii():
      return ""
  key

proc serveOne*(srv: var DashboardServer, client: Socket,
    allowWs = true): bool =
  ## One connection: parse the request line + headers + Content-Length
  ## body, dispatch to the pure handlers, write the answer, return. The
  ## caller closes (and swallows disconnects — the browser navigating
  ## away mid-stream is normal, like Python's BrokenPipeError pass) —
  ## except a WebSocket upgrade, which returns true with the socket
  ## registered in `srv.wsClients`: ownership passes to the push loop
  ## and the caller must not close it. `allowWs = false` is the
  ## posture for a caller whose loop never ticks push clients: it
  ## refuses upgrades so the dashboard client keeps polling there.
  ## Both shipped loops pass true and tick once per pass.
  let parts = client.recvLine().strip().split(' ')
  if parts.len < 2:
    return false
  let meth = parts[0]
  let target = parts[1]
  var headers = initTable[string, string]()
  while true:
    let line = client.recvLine()
    if line.strip().len == 0:
      break
    let colon = line.find(':')
    if colon > 0:
      headers[line[0 ..< colon].strip().toLowerAscii()] =
        line[colon + 1 .. ^1].strip()
  if meth == "GET" and splitTarget(target)[0] == "/api/ws" and
      wsIsUpgradeAttempt(headers):
    let key = wsUpgradeKey(headers)
    if not allowWs or key.len == 0:
      sendResponse(client, 403, "application/json",
        $(%*{"error": "websocket push refused"}))
      return false
    client.send(wsServerHandshake(key))
    let now = nowMonoMs()
    srv.wsClients.add(WsPushClient(sock: client, buffer: "",
      cursor: 0, hasCursor: false, lastSeenMs: now, lastPingMs: now,
      lastDirtyMs: now, lastEventMs: now))
    return true
  var length = 0
  try:
    length = parseInt(headers.getOrDefault("content-length", "0"))
  except ValueError:
    discard
  if length < 0:
    length = 0
  var body = ""
  var remaining = length
  while remaining > 0:
    let part = client.recv(remaining)
    if part.len == 0:
      break
    body.add(part)
    remaining -= part.len
  if meth == "GET":
    let (st, ct, b) = handleGet(srv.deps, target)
    sendResponse(client, st, ct, b)
  elif meth == "POST" and isStreamTarget(target):
    client.send("HTTP/1.1 200 OK\r\n" &
      "Content-Type: text/event-stream\r\n" &
      "Cache-Control: no-cache\r\n" &
      "Connection: close\r\n\r\n")
    proc emitFrame(frame: string) =
      client.send(frame)
    discard handleStream(srv.deps, target, body, emitFrame)
  elif meth == "POST":
    let (st, ct, b) = handlePost(srv.deps, target, body)
    sendResponse(client, st, ct, b)
  else:
    sendResponse(client, 404, "application/json",
      $(%*{"error": "unknown api path"}))
  false

proc wsSendFrame(c: var WsPushClient, opcode: int,
    payload: string): bool =
  ## One whole frame out, or false when the peer is gone. `send` may
  ## write short, so the remainder loops until it is all out.
  let wire = encodeWsFrame(opcode, payload)
  var sent = 0
  try:
    while sent < wire.len:
      let n = c.sock.send(cast[pointer](addr wire[sent]),
        wire.len - sent)
      if n <= 0:
        return false
      sent += n
  except OSError:
    return false
  true

proc wsDrainClient(c: var WsPushClient, nowMs: int64): bool =
  ## Inbound pass: every complete client frame already arrived.
  ## Ping is answered pong (payload echoed), pong refreshes
  ## liveness by arriving, close ends the client. Data frames are
  ## ignored — the push channel is one-way; a fragment tail is
  ## consumed and dropped with the rest. False = the peer is gone
  ## or the bytes were not frames. The 1ms poll recv is the A2A
  ## reader's pattern: byte-wise with a first-byte timeout, no
  ## `selectRead` on data sockets (unreliable in this sandbox; it
  ## earns its keep only on the listener below), and no wide
  ## `recv` — a sized recv waits to fill its buffer and would
  ## strand a short control frame inside the timeout.
  var drained = 0
  while drained < 65_536:
    var byte = ""
    try:
      discard c.sock.recv(byte, 1, 1)
    except TimeoutError:
      return true
    except OSError:
      return false
    if byte.len == 0:
      return false
    inc drained
    c.lastSeenMs = nowMs
    c.buffer.add(byte)
    while true:
      let size = wsFrameSize(c.buffer)
      if size < 0 or c.buffer.len < size:
        break
      var frame: WsFrame
      try:
        frame = decodeWsFrame(c.buffer)
      except ValueError:
        return false
      c.buffer = if size == c.buffer.len: ""
        else: c.buffer[size ..< c.buffer.len]
      case frame.opcode:
      of wsOpPing:
        if not wsSendFrame(c, wsOpPong, frame.payload):
          return false
      of wsOpClose:
        return false
      else:
        discard
  true

proc wsTick*(srv: var DashboardServer, nowMs: int64) =
  ## One push pass over the registered clients, paced by the
  ## injected clock: drain inbound control frames, push new trace
  ## events past each client's cursor, fire the dirty tick on its
  ## 5s cadence (the client's cue to refetch `/api/data`), ping on
  ## 30s, and reap whatever closed, garbled, or went silent past
  ## the 90s pong window. Called once per pass by both serve loops
  ## (`defaultServe` and the rig's `multiplexPass`), so a registered
  ## client never waits on a push that cannot come.
  var i = srv.wsClients.len - 1
  while i >= 0:
    var alive = wsDrainClient(srv.wsClients[i], nowMs)
    if alive and nowMs - srv.wsClients[i].lastSeenMs > 90_000:
      alive = false
    if alive and nowMs - srv.wsClients[i].lastEventMs >= 250:
      srv.wsClients[i].lastEventMs = nowMs
      let wasSync = not srv.wsClients[i].hasCursor
      let node = eventsSince(srv.deps.home, srv.wsClients[i].cursor,
        srv.wsClients[i].hasCursor, srv.deps.today)
      srv.wsClients[i].cursor = node["cursor"].getInt()
      srv.wsClients[i].hasCursor = true
      if node["events"].len > 0:
        alive = wsSendFrame(srv.wsClients[i], wsOpText,
          $(%*{"type": "events", "events": node["events"],
               "cursor": srv.wsClients[i].cursor}))
      elif wasSync:
        # The first tick only syncs the cursor (like `/api/events`
        # without one returning just the tail position): say so, so
        # the client knows the next events frame is news, not replay.
        alive = wsSendFrame(srv.wsClients[i], wsOpText,
          $(%*{"type": "sync", "cursor": srv.wsClients[i].cursor}))
    if alive and nowMs - srv.wsClients[i].lastDirtyMs >= 5_000:
      srv.wsClients[i].lastDirtyMs = nowMs
      alive = wsSendFrame(srv.wsClients[i], wsOpText,
        $(%*{"type": "dirty"}))
    if alive and nowMs - srv.wsClients[i].lastPingMs >= 30_000:
      srv.wsClients[i].lastPingMs = nowMs
      alive = wsSendFrame(srv.wsClients[i], wsOpPing, "")
    if not alive:
      try:
        srv.wsClients[i].sock.close()
      except CatchableError:
        discard
      srv.wsClients.delete(i)
    dec i

proc bindDashboardListener*(srv: DashboardServer): Socket =
  ## The dashboard listener on `srv.host:srv.port`, bound and
  ## listening — factored out of `defaultServe` so a test can hold
  ## the same listener the loop serves on.
  result = newSocket()
  result.setSockOpt(OptReuseAddr, true)
  result.bindAddr(Port(srv.port), srv.host)
  result.listen()

proc defaultServe*(srv: var DashboardServer) =
  ## The accept loop over stdlib sockets. `selectRead` over the
  ## listener with a short timeout is the tick the WebSocket push
  ## clients ride (`wsTick`); HTTP requests are still served one
  ## at a time between ticks, exactly as before — a streaming turn
  ## pauses the push while it runs, the same posture the polls
  ## always had behind it.
  var listener = bindDashboardListener(srv)
  while true:
    var handles: seq[SocketHandle] = @[listener.getFd()]
    if selectRead(handles, 50) > 0:
      var client: Socket
      listener.accept(client)
      var keep = false
      try:
        keep = serveOne(srv, client, allowWs = true)
      except CatchableError:
        discard
      if not keep:
        try:
          client.close()
        except CatchableError:
          discard
    wsTick(srv, nowMonoMs())

proc prepareDashboard*(deps: DashboardDeps,
                       taken: PortTakenFn = nil): DashboardServer =
  ## Resolve host + base port from env and walk past busy ones. A nil
  ## probe binds for real on the resolved host; tests inject a stub so
  ## preparation never touches a socket.
  let host = bindHost(deps.env)
  let base = dashboardPort(deps.env)
  let probe =
    if taken.isNil:
      let h = host
      proc(port: int): bool = defaultPortTaken(port, h)
    else:
      taken
  DashboardServer(host: host, port: pickPort(base, probe), deps: deps)

proc runDashboardCmd*(srv: var DashboardServer,
                      reconcile: GatewayHook = nil,
                      shutdown: GatewayHook = nil,
                      serve: ServeFn = nil): int =
  ## Print the URL (plus the off-loopback warning `bindHost` leaves to
  ## the caller), reconcile gateways, serve forever, shut down cleanly.
  if srv.host notin ["127.0.0.1", "::1", "localhost"]:
    echo "warning: WAKU_DASHBOARD_HOST=" & srv.host & " — the dashboard has no " &
      "authentication and its SQL console runs arbitrary SQL. " &
      "Only do this behind something that authenticates."
  echo "Waku dashboard → http://localhost:" & $srv.port &
    "  (Ctrl-C to stop)"
  if not reconcile.isNil:
    reconcile()
  try:
    if serve.isNil:
      defaultServe(srv)
    else:
      serve(srv)
  except OSError as exc:
    stderr.writeLine(exc.msg)
    return 1
  finally:
    if not shutdown.isNil:
      shutdown()
  return 0

# ---------------------------------------------------------------------------
# Live wiring: the lazy browser-gateway agent behind the chat/session
# seams. Built on first chat (like `browser_agent.get_agent`) and owned
# by the `WakuBox` — never a process global — so a failed build (no
# keys) surfaces as a chat error while the page itself keeps serving.

# `WakuBox` is declared above `DashboardDeps`, which owns one (see above).

proc pluginGraphTurn*(plugin: LoadedPlugin,
    extraNotify: Observer = nil): GraphTurn =
  ## One `plugin:<name>` graph as a `Waku.graphTurn`.
  ##
  ## `extraNotify` is fanned to every engine event alongside the turn's
  ## own observer, even when that one is nil — the `run_graph` launcher
  ## passes the tracer there, so a plugin graph launched from chat lands
  ## in the trace (and in `/api/data` runs, like gather does) instead of
  ## running unobserved. Nil keeps today's behaviour for a caller whose
  ## own turn observer already carries every event.
  ##
  ## Each binding gets its own handle (`nextHostHandle`), so two bindings can
  ## never share a live input; the gateway re-binds every turn, and a binding
  ## reused across turns is still safe because the host writes and removes
  ## the live entry around each node call (`beginHostCall`) and the turn
  ## expires the handle when the run is over (`expireHandle`).
  ##
  ## The answer contract is the one `triageGraphTurn` uses: a `result`
  ## object or a `reply` string answers, and no answer at all returns
  ## `(false, …)` so `respond` falls open to the plain loop. A plugin graph
  ## can therefore only ever add a reply, never lose one. `stream` is
  ## accepted and unused on purpose: a plugin node returns one patch, so its
  ## text arrives whole instead of streaming.
  ##
  ## One handle lives for one turn: every node and router call retires its own
  ## live entry (`beginHostCall`/`endHostCall`), and `expireHandle` closes the
  ## window a run can leave open — a graph that stopped between nodes — so a
  ## later turn cannot read this turn's input through the same handle.
  let handle = nextHostHandle()
  result = proc(userMessage: string, notify: Observer,
                stream: bool): tuple[answered: bool, res: LoopResult] =
    var state = %*{"message": userMessage}
    try:
      discard runGraph(buildPluginGraph(plugin, plugin.nodes, handle), state,
                       compose(notify, extraNotify))
    finally:
      expireHandle(handle)
    if state.jget("result").kind == JObject:
      let r = state["result"]
      var calls: seq[JsonNode] = @[]
      if r.jget("tool_calls").kind == JArray:
        for c in items(r["tool_calls"]):
          calls.add(c)
      return (true, LoopResult(reply: r.jget("reply").getStr(),
                               toolCalls: calls,
                               iterations: r.jget("iterations").getInt(1)))
    if state.jget("reply").kind == JString:
      return (true, LoopResult(reply: state["reply"].getStr(),
                               toolCalls: @[], iterations: 1))
    return (false, LoopResult())

proc liveProcessEnv*(): Table[string, string] =
  ## The process environment as a table, for the callers that accept an
  ## env table when no server table exists (in-process dashboard checks).
  result = initTable[string, string]()
  for k, v in envPairs():
    result[k] = v

proc bindTriageTurn*(w: Waku): GraphTurn =
  ## The one always-triage binder every door shares: CLI startup and its
  ## per-turn rebuild, the dashboard's `ensureWaku`/`liveChatStreamFn`,
  ## the gateway agents, and the `/triage` slash. It builds the roster
  ## from the runnable inventory (`workflowNames()` builtins plus every
  ## loaded plugin graph and installed skill, gate-checked by
  ## `agentRoster`, which also folds in the builtin workers) and binds
  ## `triageGraphTurn` with the live delegate seam, so every offered
  ## route has a worker behind it. The trace id is read per call through
  ## the captured agent, so an empty `tracer.turnId` at bind time is not
  ## a race. Never raises: any binder failure answers nil, and the
  ## caller leaves the seam nil so the turn fails open to the plain loop.
  try:
    let entries = inventoryEntries(workflowNames(),
      skillStatusesFor(w.settings.home, bundledSkillDirs()))
    let roster = agentRoster(entries)
    # A mutable local the closures capture (heap-kept with them, the
    # `buildCliApp` pattern): `runFullTurn` takes a `var Waku`, which an
    # immutable by-value parameter cannot give it.
    var agent = w
    # S18: this binder knows the offered routes (quick/full plus the
    # whole runnable roster, the same list `triageGraphTurn` offers
    # the gate). Refresh the wired decision's routes cell from it and
    # hand the binder an adapter over the agent's per-turn decision
    # cache, so a decision-resolved route skips classify's own call.
    # A bare agent (no wireMemory) has neither cell nor seam: both
    # stay nil-guarded and the graph is today's exactly.
    if not agent.session.decisionRoutesCell.isNil:
      agent.session.decisionRoutesCell.routes = @["quick", "full"] & roster
    var decisionAdapter: proc(message: string): TurnDecision {.closure.} =
      nil
    if not agent.session.decisionFor.isNil:
      decisionAdapter =
        proc(m: string): TurnDecision {.closure.} =
          agent.session.decisionFor(m, nil)
    result = triageGraphTurn(w.client, w.settings.smallModel,
      w.settings.home,
      proc(st: JsonNode, n: Observer, strm: bool): LoopResult =
        agent.runFullTurn(st.jget("message").getStr(), n, strm),
      roster,
      liveDelegateFor(roster, getAppFilename(),
        proc(): string = agent.tracer.turnId, defaultWorkerRunner,
        extra = pluginWorkerNames(roster),
        contextFn = proc(msg: string): string =
          if agent.session.retrieve.isNil: "" else: agent.session.retrieve(msg, nil)),
      decisionFor = decisionAdapter)
  except CatchableError:
    result = nil

proc ensureWaku*(box: WakuBox) =
  ## Build the shared agent once: settings → providers → client → db,
  ## with the always-triage door bound (the `buildCliApp` shape,
  ## lazy). Records the error instead of raising, so the dashboard can
  ## answer the chat with it.
  if box.built:
    return
  box.built = true
  try:
    var s = box.settings
    let key = if box.apiKey.len > 0: box.apiKey else: getEnv("WAKU_API_KEY")
    let client = clientFor(s, box.providers, key, box.dotenvPath)
    box.settings = s
    let db = connectDb(s.home)
    box.waku = newWaku(s, client, db)
    var liveEnv = initTable[string, string]()
    for k, v in envPairs():
      liveEnv[k] = v
    # The run_graph seams, read live per call: gather always, plus
    # every loaded plugin with its tool/fetch verdict. The registry
    # is built before plugins load (below), so nothing snapshots.
    let listRunnable: RunnableFn = proc(): seq[RunnableGraph] {.closure.} =
      result.add((name: "gather", needsTools: false))
      for pname in pluginGraphNames():
        let bare = if pname.startsWith(pluginGraphPrefix):
          pname[pluginGraphPrefix.len .. ^1] else: pname
        let plugin = findLoadedPlugin(bare)
        if plugin.isNil:
          continue
        # needsTools is the run_graph experimental gate's input, read
        # straight off the manifest (pluginNeedsTools) — NOT the
        # delegation eligibility verdict, which T3 widened to the
        # subset-registry boundary; deriving it from eligibility
        # would silently drop the gate (see plugins.nim).
        result.add((name: pname,
          needsTools: pluginNeedsTools(plugin.nodes)))
    let runGraph: GraphRunFn = proc(name, message: string): string {.closure.} =
      if name == "gather":
        let state = runGather(box.waku)
        let draft = state.jget("draft_path").getStr()
        let digest = state.jget("digest").getStr()
        result = "gather finished." &
          (if draft.len > 0: " Morning draft filed at " & draft & "."
           else: " No draft was filed (nothing to propose).") &
          "\n" & digest[0 ..< min(2000, digest.len)]
      else:
        let bare = if name.startsWith(pluginGraphPrefix):
          name[pluginGraphPrefix.len .. ^1] else: name
        let plugin = findLoadedPlugin(bare)
        if plugin.isNil:
          return "Unknown graph '" & name & "' (not loaded)."
        let (answered, res) = pluginGraphTurn(
          plugin, box.waku.tracer.tracerEvent())(message, nil, false)
        if not answered:
          return "Graph '" & name & "' ran but produced no answer " &
            "(no reply/result in its final state)."
        result = if res.reply.len > 0: res.reply
          else: "(graph ran but returned no reply text)"
    box.waku.tools = buildRegistry(db, s.home, s, liveSearchFetch,
      liveGhRun, livePiSeams(s.home, s.provider, s.model),
      liveAppleSeams(), box.waku.facts, box.waku.episodes,
      mcpRegistryTools(s.home, liveEnv,
        getTime().toUnix(), liveStdioFactory(), liveHttpPostFn()),
      browseFetch = liveBrowseFetch, listRunnable = listRunnable,
      runGraph = runGraph)
    # Step 3: the host table plugins call back into, then every
    # `.waku/plugins/*.so` registered as `plugin:<name>` — the same wiring
    # `buildCliApp` does, so a gateway reusing this box gets it too.
    box.waku.hostFns = newHostTable(client, box.waku.tools, s.model)
    discard loadPluginGraphs(pluginDir(s.home), addr box.waku.hostFns[])
    wireMemory(box.waku, s, db, client, bundledSkillDirs())
    # The always-triage door, through the one shared binder, so a
    # gateway (or a build that never rebinds per turn) still runs the
    # agent route. A binder failure leaves the seam nil: fail-open.
    box.waku.graphTurn = bindTriageTurn(box.waku)
    box.waku.session.sessionId =
      if box.sessionId.len > 0: box.sessionId
      else: "dashboard-" & format(now(), "yyyyMMdd-HHmmss")
  except CatchableError as exc:
    box.buildError = errorText(exc)

proc donePayload*(box: WakuBox, res: LoopResult, gate, cons, route,
                  triageEv: JsonNode, latencyMs: int,
                  agents: JsonNode = nil,
                  turnId: string = ""): JsonNode =
  ## The terminal `done` event both chat doors share (the non-streaming
  ## `chat` keeps the final one — the one-implementation rule from
  ## Python). Tool outputs classify ok/error (the `warn` middle state
  ## has no seam in `app.statusOf`, so warn-ish outputs read ok).
  ##
  ## `turn_id` at the top level (chat-waterfall-link T1): the live card's
  ## "View waterfall" link reads it, so it cannot ride only inside the
  ## receipt. Precedence: the caller's `turnId` (the stream door passes
  ## the receipt's id — by emit time `endTurn` has already reset the
  ## tracer), then a turn still open on the tracer, then `res.turnId`
  ## (B8: stamped by `respond` from the meta snapshot, so it survives a
  ## receipt that never landed), then the receipt's own id. Nowhere
  ## named — slash doors, older literals — it reads "" and the
  ## frontend draws no link.
  let quick = route.kind == JObject and
    route.jget("target").getStr() == "quick_reply"
  var tools = newJArray()
  for c in res.toolCalls:
    let output = c.jget("output").getStr()
    var summary = output.split(". ")[0]
    if summary.len > 120:
      summary = summary[0 ..< 120]
    tools.add(%*{"tool": c.jget("tool").getStr(),
                   "args": c.jget("args"), "output": output,
                   "status": statusOf(output), "summary": summary})
  var gateObj: JsonNode = newJNull()
  if gate.kind == JObject:
    gateObj = %*{"decision": gate.jget("decision"),
                   "reason": gate.jget("reason")}
  var graphObj: JsonNode = newJNull()
  if route.kind == JObject:
    graphObj = %*{"workflow": route.jget("workflow").getStr("triage"),
      "route": %(if quick: "quick" else: "full"),
      "target": route.jget("target").getStr(),
      "reason": (if triageEv.kind == JObject: triageEv.jget("reason")
                   else: %"")}
  var consObj: JsonNode = newJNull()
  if cons.kind == JObject:
    consObj = %*{"new_facts": cons.jget("new_facts")}
  let effTurnId =
    if turnId.len > 0: turnId
    elif not box.waku.tracer.isNil and box.waku.tracer.turnId.len > 0:
      box.waku.tracer.turnId
    elif res.turnId.len > 0: res.turnId
    elif res.receipt.kind == JObject:
      res.receipt.jget("turn_id").getStr()
    else: ""
  %*{"reply": res.reply, "gate": gateObj, "graph": graphObj,
     "tools": tools, "consolidation": consObj,
     "agents": (if agents != nil: agents else: newJArray()),
     "iterations": res.iterations, "latency_ms": latencyMs,
     "model": (if quick: box.waku.settings.smallModel
                 else: box.waku.settings.model),
     "receipt": res.receipt, "turn_id": effTurnId}

type
  SlashConnectFn* = proc(arg, home: string): string {.closure.}
    ## `/connect <name>` without a turn: tests stub the reply, the
    ## binary signs in for real (nil below builds the live seams).
  SlashWorkflowFn* = proc(arg: string, emit: SseEmit): JsonNode {.closure.}
    ## One named workflow run: the state `composeWorkflowDone` renders.
    ## Nil runs the live wiring over `box`.

proc liveSlashConnect*(arg: string, box: WakuBox): string =
  ## `/connect` inside the chat: the dashboard runs on your machine, so
  ## the browser flow happens in-process — no shell, no terminal. Same
  ## live adapters `runConnectCmd` wires for the CLI.
  if arg.len == 0:
    return connectUsage()
  var env = initTable[string, string]()
  for k, v in envPairs():
    env[k] = v
  let nowUnix = getTime().toUnix()
  let google = GoogleSeams(openBrowser: openBrowserLive,
    listenLoopback: listenGoogleLoopbackLive, exchange: exchangeGoogleLive,
    nowUnix: nowUnix)
  let livePost: HttpPostFn =
    proc(url, body, sessionId, bearer: string): HttpResult {.closure.} =
      liveHttpPost(url, body, sessionId, bearer)
  let liveFactory: StdioFactory =
    proc(spec: McpServerSpec): ExchangeFn {.closure.} =
      startStdioExchange(spec.command, spec.args, spec.env)
  let flow = oauthFlowWith(liveHttpPost, liveHttpGet, openBrowserLive,
    waitCallbackLive, liveRandInt)
  let signIn: MemorySignInFn =
    proc(home, name: string): tuple[ok: bool, msg: string,
        identity: string] {.closure.} =
      let (ok, msg) = mcpLogin(home, name, env, livePost, liveFactory,
        nowUnix, oauthFlow = flow)
      (ok, msg,
        if ok: mcpIdentity(authFilePath(home, name), nowUnix) else: "")
  return connectIntegration(arg, box.settings.home, google, signIn)

proc runSlashCommand*(message: string, box: WakuBox, emit: SseEmit,
    connect: SlashConnectFn = nil, gather: SlashWorkflowFn = nil,
    triage: SlashWorkflowFn = nil): bool =
  ## A leading `/command` from the chat box, answered without a turn.
  ## False when the message is not a command — the caller runs its turn.
  ## Runners are injected so tests never build an agent or a browser;
  ## nil runs the live wiring over `box`.
  let (isCmd, name, arg) = parseCommand(message)
  if not isCmd:
    return false
  proc doneOk(reply: string): JsonNode =
    %*{"reply": reply, "tools": newJArray(), "iterations": 0,
        "latency_ms": 0, "gate": newJNull()}
  if name == "connect":
    let reply =
      if connect != nil: connect(arg, box.settings.home)
      else: liveSlashConnect(arg, box)
    emit("done", doneOk(reply))
    return true
  if name in ["graphs", "help", "?"]:
    emit("done", doneOk(describeCommands()))
    return true
  let t0 = now()
  let ms = proc(): int = int((now() - t0).inMilliseconds)
  proc fail(reply: string) =
    emit("done", %*{"reply": reply, "tools": newJArray(),
                       "iterations": 0, "gate": newJNull()})
  if name == "gather":
    var state: JsonNode
    try:
      if gather != nil:
        state = gather(arg, emit)
      else:
        box.ensureWaku()
        if box.buildError.len > 0:
          emit("done", %*{"error": box.buildError})
          return true
        state = runGather(box.waku,
          proc(kind: string, ev: JsonNode) {.closure.} = emit(kind, ev))
      if arg.len > 0:
        state["ignored_argument"] = %arg
    except CatchableError as exc:
      fail("`/gather` failed: " & errorText(exc))
      return true
    emit("done", composeWorkflowDone(state, "gather", ms()))
    return true
  if name == "triage":
    if arg.len == 0:
      emit("done", doneOk(triageUsage))
      return true
    var state: JsonNode
    try:
      if triage != nil:
        state = triage(arg, emit)
      else:
        box.ensureWaku()
        if box.buildError.len > 0:
          emit("done", %*{"error": box.buildError})
          return true
        let turn = bindTriageTurn(box.waku)
        if turn.isNil:
          state = %*{"digest": "", "answered": false}
        else:
          let (answered, res) = turn(arg,
            proc(kind: string, ev: JsonNode) {.closure.} = emit(kind, ev),
            true)
          state = %*{"digest": res.reply, "answered": answered}
    except CatchableError as exc:
      fail("`/triage` failed: " & errorText(exc))
      return true
    emit("done", composeWorkflowDone(state, "triage", ms()))
    return true
  emit("done", doneOk(unknownCommandReply(name)))
  return true

proc liveProviderProbe*(providers: seq[Provider], home: string,
    fetch: catalog.FetchFn): ProbeFn =
  ## Port of `_provider_probe`: list this provider's models with no
  ## cache — a Save validates the candidate key/endpoint, never a
  ## cached result. A listed error raises, like Python's `ValueError`.
  result = proc(values: Table[string, string]) {.closure.} =
    var name = ""
    for p in providers:
      if p.keyEnv.len > 0 and values.hasKey(p.keyEnv):
        name = p.name
        break
    if name.len == 0:
      return
    let listed = listModels(CatalogSettings(home: home, provider: name,
      model: "", smallModel: "", baseUrl: "", apiKey: ""), providers,
      fetch, onlyProvider = name, useCache = false)
    if listed.jget("error").getStr().len > 0:
      raise newException(ValueError, listed.jget("error").getStr())

proc closeQuietly(sock: Socket) =
  ## Close without ever raising, so a `finally` that calls it cannot
  ## swallow whatever was unwinding (the `test_tls` finally-shape gate
  ## scans for `except` inside `finally` blocks and fails on it).
  try:
    sock.close()
  except OSError:
    discard

proc liveProbes*(): Table[string, ProbeFn] =
  ## The portable connection probes: Tavily (one search call), OTLP
  ## (one TCP dial), GitLab (`GET /api/v4/user`) and the two Apple
  ## automation checks. Notion needs its SDK and Google Calendar needs
  ## its API client — both stay honestly unprobed, like the dashboard says.
  result["tavily"] =
    proc(values: Table[string, string]) {.closure.} =
      let key = values.getOrDefault("TAVILY_API_KEY", "")
      let body = $(%*{"api_key": key, "query": "health check",
                       "max_results": 1})
      let (ok, text) = liveSearchFetch(tavilyUrl, "POST", body, "")
      if not ok:
        raise newException(ValueError,
          "Tavily unreachable (network or TLS): " & text)
      try:
        discard parseJson(text)
      except JsonParsingError as exc:
        raise newException(ValueError, "Tavily answered badly: " &
          exc.msg)
  result["otel"] =
    proc(values: Table[string, string]) {.closure.} =
      var endpoint = values.getOrDefault("OTEL_EXPORTER_OTLP_ENDPOINT",
        "").strip()
      if "://" in endpoint:
        endpoint = endpoint.split("://", 1)[1]
      for bad in ["/", "?", "#", "@"]:
        if bad in endpoint:
          raise newException(ValueError,
            "OTLP endpoint must be host:port (for example localhost:4317)")
      let parts = endpoint.split(':')
      if parts.len != 2:
        raise newException(ValueError,
          "OTLP endpoint must be host:port (for example localhost:4317)")
      var port = 0
      try:
        port = parseInt(parts[1])
      except ValueError:
        raise newException(ValueError,
          "OTLP endpoint must be a valid host:port")
      if parts[0].len == 0 or port <= 0 or port > 65535:
        raise newException(ValueError,
          "OTLP endpoint must be host:port (for example localhost:4317)")
      var sock = newSocket()
      try:
        sock.connect(parts[0], Port(port), timeout = 3000)
      except OSError as exc:
        closeQuietly(sock)
        raise newException(ValueError,
          "OTLP collector refused: " & exc.msg)
      finally:
        closeQuietly(sock)
  result["apple_calendar"] =
    proc(values: Table[string, string]) {.closure.} =
      if hostOS != "macosx":
        raise newException(ValueError, "Apple Calendar probe is macOS-only.")
      let script = "tell application \"Calendar\"\n" &
        "  repeat with cal in calendars\n" &
        "    try\n" &
        "      if writable of cal then return name of cal\n" &
        "    end try\n" &
        "  repeat\nend tell\nreturn \"\""
      let res = runProcess(@["osascript", "-e", script],
        timeoutSec = 15)
      if res.timedOut:
        raise newException(ValueError,
          "Apple Calendar probe timed out after 15s; Calendar.app may " &
          "be slow or waiting for Automation permission.")
      if res.code != 0:
        let detail = res.stderr.strip()
        raise newException(ValueError, "Apple Calendar probe failed: " &
          (if detail.len > 0: detail[0 ..< min(200, detail.len)]
           else: "failed"))
      if res.stdout.strip().len == 0:
        raise newException(ValueError,
          "Apple Calendar has no writable calendars.")
  result["apple_tools"] =
    proc(values: Table[string, string]) {.closure.} =
      if hostOS != "macosx":
        raise newException(ValueError, "Apple Tools probe is macOS-only.")
      var failures: seq[string] = @[]
      for app in probeApps:
        let res = runProcess(@["osascript", "-e",
          "tell application \"" & app & "\" to return version"],
          timeoutSec = 8)
        if res.timedOut or res.code != 0:
          let detail = if res.timedOut: "timed out"
                       else: res.stderr.strip()
          failures.add(app & ": " & detail)
      if failures.len > 0:
        raise newException(ValueError, "Apple Tools probe failed: " &
          failures.join("; "))
  # GitLab: the row's own probe (GET $base/user), so the card's test button
  # and the tool agree on what "connected" means. The seam is the live GET;
  # tests inject their own probe table instead of reaching this one.
  result["gitlab"] = gitlabProbe(liveGitlabGet)

proc liveGraphStream*(box: WakuBox, payload: JsonNode,
    emit: SseEmit) =
  ## Port of `graph_stream`: run the named workflow, streaming the
  ## engine's own events (never node output, so a digest cannot leak
  ## into a frame), then done. Unknown names answer honestly, like the
  ## pinned-but-later routes.
  let name = jsonStr(payload.jget("workflow")).strip()
  if name != "gather" and name != "triage":
    emit("done", %*{"error": "unknown workflow '" & name & "'"})
    return
  box.ensureWaku()
  if box.buildError.len > 0:
    emit("done", %*{"error": box.buildError})
    return
  proc forward(kind: string, ev: JsonNode) {.closure.} = emit(kind, ev)
  try:
    if name == "gather":
      let state = runGather(box.waku, forward)
      emit("done", %*{"workflow": name,
        "digest": state.jget("digest").getStr()[0 ..< min(4000,
          state.jget("digest").getStr().len)],
        "draft_path": state.jget("draft_path").getStr(),
        "errors": state.jget("errors")})
    else:
      emit("done", %*{"workflow": name, "digest": triageUsage,
        "draft_path": "", "errors": newJObject()})
  except CatchableError as exc:
    emit("done", %*{"error": errorText(exc)})

proc liveChatStreamFn*(box: WakuBox): ChatStreamFn =
  ## `chat_stream` against the live agent: gate/tool/text events as they
  ## happen (the browser lights the diagram from these), then done.
  ##
  ## The triage seam is re-bound EVERY turn, once the agent exists and
  ## before `respond` reads it: `bindTriageTurn` rebuilds the roster
  ## from the live inventory, so a plugin installed since the last turn
  ## is offered on this one — the per-turn pattern the CLI and the
  ## gateways share. A binder failure leaves the seam nil: fail-open.
  result = proc(message: string, emit: SseEmit) {.closure.} =
    if runSlashCommand(message, box, emit):
      return
    box.ensureWaku()
    if box.buildError.len > 0:
      emit("done", %*{"error": box.buildError})
      return
    box.waku.graphTurn = bindTriageTurn(box.waku)
    var gate: JsonNode = newJNull()
    var cons: JsonNode = newJNull()
    var route: JsonNode = newJNull()
    var triageEv: JsonNode = newJNull()
    var delegations: seq[JsonNode] = @[]
    var completions: seq[JsonNode] = @[]
    var costs: seq[JsonNode] = @[]
    var failedAgents: seq[string] = @[]
    proc observer(kind: string, ev: JsonNode) =
      if kind == "gate":
        gate = ev
      elif kind == "consolidation":
        cons = ev
      elif kind == "route":
        route = ev
      elif kind == "triage":
        triageEv = ev
      elif kind == "delegation":
        delegations.add(copy(ev))
      elif kind == "worker_done" or kind == "worker_error":
        completions.add(copy(ev))
        if kind == "worker_error":
          failedAgents.add(ev.jget("agent").getStr())
      elif kind == "delegation_error":
        failedAgents.add(ev.jget("agent").getStr())
      elif kind == "cost":
        var model = ev.jget("model").getStr()
        if model.len == 0:
          model = box.waku.tracer.model
        let usage = if ev.jget("usage").kind == JObject: ev.jget("usage")
          else: ev
        let dollars = llmCost(box.waku.tracer.provider, model, usage)
        costs.add(%*{"agent": ev.jget("agent").getStr(),
          "trace_id": ev.jget("trace_id").getStr(),
          "turn_id": ev.jget("turn_id").getStr(),
          "cost_usd": dollars})
      emit(kind, ev)
    let t0 = now()
    try:
      let res = box.waku.respond(message, observer, "dashboard", true)
      # chat-waterfall-link T1: `respond` ended the turn, so the tracer's
      # `turnId` is already reset here — the receipt still carries the id
      # (the tracer is the fallback for a door that emits mid-turn).
      emit("done", donePayload(box, res, gate, cons, route, triageEv,
        int((now() - t0).inMilliseconds),
        doneAgents(delegations, completions, costs, failedAgents),
        turnId = (if res.receipt.kind == JObject:
                    res.receipt.jget("turn_id").getStr()
                  else: box.waku.tracer.turnId)))
    except CatchableError as exc:
      emit("done", %*{"error": errorText(exc)})

proc liveChatFn*(box: WakuBox,
    envOf: proc(): Table[string, string] {.closure.} = nil): ChatFn =
  ## `chat` against the live agent: drive the streaming turn, keep done.
  ## A leading `/command` is answered by the slash table inside the
  ## stream (node events pass through, only `done` is kept).
  ## `envOf` is the same selector table the stream re-resolves against
  ## each turn.
  result = proc(message: string): JsonNode {.closure.} =
    # No eager `ensureWaku` here: the stream answers `/command` without
    # an agent, and builds it (or its error) only when a turn needs one
    # — the one-implementation rule from Python's shared accumulator.
    var final: JsonNode = newJObject()
    proc collect(kind: string, ev: JsonNode) =
      if kind == "done":
        final = ev
    liveChatStreamFn(box)(message, collect)
    return final

proc liveSessionFn*(box: WakuBox): SessionFn =
  ## `session_action` against the live agent: `history` never touches it
  ## (direct db read, safe to poll); `new`/`switch` move its session.
  result = proc(payload: JsonNode): JsonNode {.closure.} =
    let action = jsonStr(payload.jget("action"))
    if action == "history":
      let sid = jsonStr(payload.jget("id"))
      let sidOr = if sid.len > 0: sid else: "default"
      return %*{"ok": true, "session_id": sidOr,
                  "history": threadHistory(box.settings.home, sidOr)}
    box.ensureWaku()
    if box.buildError.len > 0:
      return %*{"error": box.buildError}
    if action == "new":
      let sid = "s-" & format(now(), "yyyyMMdd-HHmmss")
      box.waku.session.startNew(sid)
      return %*{"ok": true, "session_id": sid, "history": newJArray()}
    if action == "switch":
      let sid = jsonStr(payload.jget("id"))
      let sidOr = if sid.len > 0: sid else: "default"
      box.waku.session.switch(sid)
      return %*{"ok": true, "session_id": sidOr, "history":
        threadHistory(box.waku.settings.home, sidOr)}
    return %*{"error": "unknown action " & action}

proc liveVoiceFn*(envOf: proc(): Table[string, string] {.closure.} = nil,
    run: RunCommandFn = nil): VoiceFn =
  ## `voice` against the external STT engine: the browser already sends a
  ## WAV blob, so this writes it to a temp file and runs
  ## `WAKU_STT_COMMAND` over it, like `waku voice` does. Empty audio and
  ## a missing command answer an honest JSON error (never a 500); an
  ## engine failure carries the redacted `engineFailure` line. `envOf` is
  ## the server's live env table when one exists (a Connections save
  ## applies to the next transcription), the process environment
  ## otherwise. `run` is the injectable engine seam (tests script it);
  ## nil means the live subprocess.
  result = proc(raw: string): JsonNode {.closure.} =
    if raw.len == 0:
      return %*{"error": "no audio received"}
    let env = if envOf.isNil: liveProcessEnv() else: envOf()
    let command = env.getOrDefault("WAKU_STT_COMMAND", "").strip()
    if command.len == 0:
      return %*{"error": externalSttMissing}
    let tmp = getTempDir() / ("waku-voice-dash-" & $getCurrentProcessId() &
      "-" & $toUnix(getTime()) & "-" & $getMonoTime().ticks & ".wav")
    try:
      writeFile(tmp, raw)
    except CatchableError as exc:
      return %*{"error": "transcription failed: " & errorText(exc)}
    try:
      let engine = if run.isNil: runCommandLive else: run
      return %*{"text": externalStt(engine, command, tmp)}
    except CatchableError as exc:
      return %*{"error": errorText(exc)}
    finally:
      discard tryRemoveFile(tmp)

proc liveCatalogFetch*(url, key: string): string =
  ## The catalog `FetchFn` with a live client: stdlib GET with a 15s
  ## timeout. Non-2xx raises, like the transport — `listModels` turns it
  ## into the listed=false shape, never a 500. The client comes from
  ## `http.nim`'s one helper, so a catalog URL gets the TLS context in a
  ## `-d:wakuTls` build.
  var client = newTlsHttpClient(timeout = 15000)
  try:
    if key.len > 0:
      client.headers = newHttpHeaders({"Authorization": "Bearer " & key})
    return client.getContent(url)
  finally:
    client.close()

proc findStaticDir*(): string =
  ## Locate the dashboard frontend in a checkout, trying the caller's
  ## working directory first (repo checkout layout) and the binary
  ## directory last — the same shape as the provider-registry lookup in
  ## `waku.nim`. `""` when no checkout is on disk anywhere: that is the
  ## shipped-binary case, and the compile-time embed answers the SPA
  ## routes instead of the filesystem.
  for candidate in ["data/static", "../data/static",
      "../../data/static"]:
    if dirExists(candidate):
      return candidate
  let besideBin = getAppDir() / "static"
  if dirExists(besideBin):
    return besideBin
  ""

proc memoryExampleFor*(staticDir: string): string =
  ## The shipped probe fixture next to a checkout's static dir
  ## (`<repo>/evals/memory_arena.json`), or "" in a bare binary — then
  ## `/api/memory-arena` answers `available: false`, like the pip wheel
  ## that never shipped `evals/`. With no checkout there is no directory
  ## to walk up from, so the same two levels are measured from the
  ## working directory: the spot a developer's checkout runs in.
  let root = if staticDir.len > 0: staticDir else: "."
  let cand = normalizedPath(root / ".." / ".." / "evals" /
    "memory_arena.json")
  if fileExists(cand): cand else: ""

proc liveGraphStreamFn*(box: WakuBox): GraphStreamFn =
  ## The `GraphStreamFn` seam over `liveGraphStream`.
  result = proc(payload: JsonNode, emit: SseEmit) {.closure.} =
    liveGraphStream(box, payload, emit)

proc buildDashboardDeps*(providers: seq[Provider], settings: Settings,
                         dotenvPath: string): DashboardDeps =
  ## Live deps for the server: process env as the table, live catalog
  ## fetch, the lazy agent box behind the chat/session/graph seams, and
  ## the live connection probes. No network, no disk writes, no agent
  ## build here — first chat (or race, or probe) pays.
  var env = initTable[string, string]()
  for k, v in envPairs():
    env[k] = v
  let box = WakuBox(providers: providers, dotenvPath: dotenvPath,
    settings: settings)
  let staticDir = findStaticDir()
  # S14d: `skill_graph_propose` drafts with the dashboard's own model call,
  # built from the configured provider the way the turn judge is
  # (`makeLiveTurnJudge` in `serveDashboardCmd`). The arena box here carries
  # only what a one-prompt call reads — the home for the ledger, the
  # registry rows and the key lookup — so it stays free of the contest
  # seams (github, apple, MCP, the Jev caller) the process entry builds for
  # a race. No provider means nil: the route answers its honest "no model
  # backend" sentence rather than drafting against a provider nobody
  # configured.
  var draftFn: SkillGraphDraftFn = nil
  if settings.provider.len > 0:
    draftFn = makeLiveSkillGraphDraft(ArenaDeps(home: settings.home,
      providers: providers, dotenvPath: dotenvPath,
      apiKey: settings.apiKey), settings.provider)
  DashboardDeps(home: settings.home, staticDir: staticDir, box: box,
    provider: settings.provider, model: settings.model,
    smallModel: settings.smallModel, baseUrl: settings.baseUrl,
    apiKey: settings.apiKey, providers: providers, env: env,
    fetch: liveCatalogFetch, today: "", nowIso: "",
    dotenvPath: dotenvPath, hostOs: "", chatFn: liveChatFn(box),
    chatStreamFn: liveChatStreamFn(box),
    graphStreamFn: liveGraphStreamFn(box), voiceFn: liveVoiceFn(),
    sessionFn: liveSessionFn(box), revealProbe: nil, revealOpen: nil,
    raceFn: nil, judgeFn: nil, turnJudgeFn: nil, skillGraphDraftFn: draftFn,
    memoryRunFn: nil, judgmentRaceFn: nil,
    hostedListFn: nil, hostedWipeFn: nil,
    judgmentSuites: suiteList(allSuites()),
    memoryExample: memoryExampleFor(staticDir), store: nil,
    probes: liveProbes(),
    providerProbe: liveProviderProbe(providers, settings.home,
      liveCatalogFetch),
    rebuild: nil, gatewayReload: nil,
    gatewayStatus: nil)

# ---------------------------------------------------------------------------
# Gateway supervision (7d2-3) — the supervisor `dashboard.py::main` builds,
# the seams the connections panel reads, and the ONE serve loop that stands
# in for the three threads Python gives this process.
#
# Python builds `GatewaySupervisor({"telegram": start_telegram, ...},
# {key: field names for the gateway rows})`, registers its `status` as the
# status provider and its `reconcile` as the reloader, reconciles before
# `serve_forever()` and shuts down after. The port does the same with
# `gateway.nim`'s `Supervisor`, the three 7d1/7d2 starters, and
# `integrations.gatewayEnvFields` for the fields — the same registry table
# the panel renders, so a row and its fingerprint cannot drift apart.
#
# What an idle pass pays is `dashboardIdleWaitMs`, grown per empty telegram
# poll up to a ceiling (`telegramIdleWaitMs`): Python's poller waits inside
# a long-poll on its own thread, and this loop's `timeout=0` poll would
# otherwise ask Telegram four times a second all day.
#
# The three differences are all the price of one thread, all documented at
# the proc that owns them: `gatewayTick` pumps telegram's long-poll and one
# step of the Discord gateway between browser requests (Python runs both on
# daemon threads), `multiplexServe` answers the WhatsApp webhook off the
# same loop (`TakeConn`), and every take is a select with a bounded wait so
# a pass never parks. A gateway TURN still blocks the dashboard while it
# runs — the posture 8b already accepted for streaming chat turns.

const
  telegramStartingLine* = "(telegram) starting:"
    ## Python's `start_in_background` first line, printed by the wiring here
    ## (7d1's `telegramStarter` deliberately stays about the lifecycle).
  discordStartingLine* = "(discord) starting:"
    ## The same line for the Discord gateway.
  discordDialBudget* = 5
    ## Consecutive dials one supervised gateway may burn before it stops
    ## itself. `discordServe` caps a command's dials the same way; here the
    ## cap keeps a gateway that accepts and drops every session from
    ## re-dialling every pass forever, which is the same hot-loop shape
    ## that cap exists to prevent.
  discordDialBudgetLine* = "(discord) gave up after " & $discordDialBudget &
    " connections in a row — save the settings or restart the dashboard"
    ## Said once, plainly, when the budget runs out (the panel reads the
    ## stopped handle; this line says why nobody is answering).
  gatewayTickPollTimeout* = 0
    ## The dashboard's telegram long-poll, in seconds: ZERO, so a poll
    ## returns whatever Telegram already has and never holds a browser
    ## request behind a server-side wait. Python's poller thread can afford
    ## its 30 (and PTB's 10); a tick between requests cannot.
  dashboardIdleWaitMs* = 250
    ## What a pass that found nothing pays before looking again. This is the
    ## sleep that stands in for "three threads": a burst of requests is
    ## drained back-to-back (a pass that served one skips the wait), and an
    ## idle pass pays this until `telegramIdleWaitMs` grows it.
  telegramBackoffFactor* = 2
    ## How much longer each FURTHER empty telegram poll makes an idle pass
    ## wait. Python never needed it: its poller is a thread blocked in a
    ## 30-second long-poll, so an idle bot waits inside `getUpdates` instead
    ## of asking again. The dashboard's poll is `timeout=0` between browser
    ## requests, so an idle bot asks about updates four times a second all
    ## day — which is what this stops, at the cost of latency nobody
    ## notices on an idle bot (Telegram queues the update; the poll finds
    ## it).
  telegramBackoffMaxMs* = 2000
    ## The ceiling on that wait: at most one `getUpdates` every two seconds,
    ## so an idle bot spends 30 requests a minute instead of 240. The cost of
    ## the ceiling is LATENCY and never a lost message — an update that
    ## arrives is still answered, within this window. A busy bot never pays
    ## it, because any activity resets the counter.
  discordTickTimeoutMs* = 250
    ## One read of the Discord socket per pass: long enough not to spin,
    ## short enough that a heartbeat's answer is on its way within a tick.

type
  GatewayRespondFn* = proc(source: string): RespondFn {.closure.}
    ## The agent turn for one named gateway. Built ONCE per rig (Python
    ## builds its runner inside `start_in_background`) and lazily per turn:
    ## a dashboard with no keys set never builds an agent, and a build
    ## failure surfaces as the turn's error instead of a dead gateway.
  GatewayHooks* = object
    ## Everything the supervised gateways reach outside this module. A
    ## process passes the real clients; a test passes recorded ones, so
    ## `nimble test` still opens zero sockets (the Bot API, the Graph API,
    ## the Discord REST client, the gateway dial and the webhook bind are
    ## all here).
    envOf*: proc(): Table[string, string] {.closure.}
      ## The credentials, read LIVE on every call — Python's `os.environ`,
      ## the same live mapping the connections panel writes. It is a seam
      ## and not a stored `Table` for one measured reason: a Nim `Table` is
      ## a VALUE whose assignment copies its buffer, so a rig holding a copy
      ## of the panel's env would go on reading the values it was built with
      ## — saving a brand-new bot token would reconcile against the table
      ## from startup and look like nothing had happened until a restart.
      ## Returning a fresh copy per call costs one header and buys the one
      ## property that matters: it is read where the panel writes it.
    logger*: LogFn
      ## The terminal mirror both `you › …` and every failure line uses.
    respond*: GatewayRespondFn
    telegramHttp*: TelegramHttpFn
    whatsappHttp*: WhatsappHttpFn
    discordHttp*: DiscordHttpFn
    discordDial*: DiscordDialFn
    openWebhook*: proc(host: string, port: int): Socket {.closure.}
      ## The webhook bind itself, so the bind-FAILURE path (a busy port,
      ## which Python's `start_in_background` also raises) is pinnable
      ## without a socket. Nil means the real bind; it raises `OSError`
      ## when the port is taken, and the supervisor reports that as the
      ## gateway's error and rolls the save back.
    now*: DiscordNowFn
      ## The heartbeat/spend clock; nil means `epochTime()`, like
      ## `discordRun`'s own default.
    webhookHost*: string
    webhookPort*: int
      ## Where the supervised WhatsApp listener binds — Python's
      ## `("0.0.0.0", 5000)`, kept as parameters so a second gateway (or a
      ## test) can move it.
  GatewayRig* = ref object
    ## One supervised dashboard: the supervisor, the three handles it
    ## supervises, their agent turns, and the three sockets the loop owns
    ## (browser listener, webhook listener, gateway socket). A `ref` because
    ## the seams outlive the call that built them and the handles' runners
    ## are mutated by turns.
    sup*: Supervisor
    hooks*: GatewayHooks
    logger*: LogFn
    telegram*: TelegramLive
    whatsapp*: WhatsappLive
    discord*: DiscordLive
    telegramTurn*: RespondFn
    whatsappTurn*: RespondFn
    discordTurn*: RespondFn
    browser*: Socket
    webhook*: Socket
    gateway*: DiscordWire
    discordIdleMs*: int
    discordDials*: int
    telegramEmptyPolls*: int
      ## CONSECUTIVE telegram polls that ran no turn, and what the idle wait
      ## is grown from. Counted where the poll runs and cleared by any
      ## gateway activity (a turn, a webhook request, a frame off the
      ## Discord socket) — the "consecutive" part is what keeps a bot that
      ## speaks every few minutes at the base cadence.
      ##
      ## A poll that never ran (nothing configured, a stopped poller) is not
      ## counted and clears nothing: no evidence, no verdict. The browser
      ## channel is deliberately NOT activity here — it is what this loop
      ## serves, not what the bot is doing, so a person refreshing the panel
      ## must not hand the bot back its four-polls-a-second cadence. The wait
      ## is a `select` over the listeners, so their request still wakes the
      ## loop the moment it lands, whatever the window says.
    schedulerAt*: int64
      ## The last Unix second the C2b ticker ran, so the loop pays at most
      ## one store read a second instead of one per pass. A minute is the
      ## smallest interval a task can have, so a second of slack costs a
      ## due task nothing.

proc loggerOf*(hooks: GatewayHooks): LogFn =
  ## The terminal mirror, or the plain stdout default every gateway command
  ## uses (`gatewayLog(nil)` in `waku.nim`) when no seam was injected.
  if hooks.logger.isNil:
    result = proc(line: string) = echo line
  else:
    result = hooks.logger

proc gatewayReportStatus*(report: GatewayReport): IntegrationStatus =
  ## Python's handle `status()` shape (`GatewayReport` → the panel's
  ## status): `CONNECTED` when the gateway is healthy, `ERROR` plus its
  ## message otherwise. No `installedButUnconfigured` here — a gateway
  ## that never became ready says so in the message (`"starting"`).
  if report.ok:
    return IntegrationStatus(state: connected)
  return IntegrationStatus(state: error, message: report.message)

proc closeWebhook(rig: GatewayRig) =
  ## The listener goes with the handle (`server_close()` in Python, folded
  ## into the stop seam): a webhook with no server behind it would answer
  ## requests the supervisor believes are stopped.
  if rig.webhook.isNil:
    return
  try:
    rig.webhook.close()
  except CatchableError:
    discard
  rig.webhook = nil

proc closeBrowser(rig: GatewayRig) =
  ## The browser listener goes too at shutdown: the loop has already
  ## returned, and leaving the port bound would make the next start walk
  ## past it for no reason.
  if rig.browser.isNil:
    return
  try:
    rig.browser.close()
  except CatchableError:
    discard
  rig.browser = nil

proc dropGateway(rig: GatewayRig) =
  ## The Discord connection goes with its handle, for the same reason the
  ## webhook listener does. Divergence worth naming: `DiscordWire` is the
  ## protocol's transport (a recv closure, a send closure and the read
  ## buffer) and has no `close` — the socket belongs to whoever dialled it,
  ## which `liveDiscordWire` documents. So dropping the reference is all
  ## the supervisor can do here, and all it needs to: a dropped wire is
  ## never pumped again, and the next dial opens its own socket.
  rig.gateway = nil
  rig.discordIdleMs = 0

proc stopHook*(rig: GatewayRig): StopFn =
  ## The supervisor's single `stop` seam, dispatched by key over 7d1's
  ## three adapters — and the one place a stopped gateway's sockets go,
  ## which is Python's `shutdown()` closing the server it started.
  result = proc(key: string) {.closure.} =
    case key
    of "telegram":
      telegramStopFn(rig.telegram)(key)
    of "discord":
      discordStopFn(rig.discord)(key)
      rig.dropGateway()
    of "whatsapp":
      whatsappStopFn(rig.whatsapp)(key)
      rig.closeWebhook()
    else:
      discard   # an unknown key has nothing to stop, like Python's `.get`

proc statusSeam(rig: GatewayRig): StatusFn =
  ## One `statusOf` for the supervisor's `reconcile`/`status`, over the
  ## three handle adapters. A raising status becomes an error report
  ## inside `supervisorStatus`, exactly like Python's `except`.
  result = proc(key: string): GatewayReport {.closure.} =
    case key
    of "telegram": telegramStatusFn(rig.telegram)(key)
    of "discord": discordStatusFn(rig.discord)(key)
    of "whatsapp": whatsappStatusFn(rig.whatsapp)(key)
    else: raise newException(CatchableError, "unknown gateway: " & key)

proc liveWebhookBind*(host: string, port: int): Socket =
  ## The real webhook bind: `0.0.0.0:5000` by default, exactly Python's
  ## `ThreadingHTTPServer(("0.0.0.0", 5000), handler)`. Raises `OSError`
  ## when the port is busy — the failure the supervisor is built to report.
  var listener = newSocket()
  try:
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(port), host)
    listener.listen()
  except CatchableError:
    if not listener.isNil:
      try:
        listener.close()
      except CatchableError:
        discard
    raise
  listener

proc openWebhook(rig: GatewayRig) =
  ## Bind the supervised webhook listener: Python's
  ## `ThreadingHTTPServer(("0.0.0.0", 5000), handler)` inside
  ## `start_in_background`, with the port's own two startup lines (the
  ## third, `Ctrl-C to stop.`, belongs to the standalone command — the
  ## dashboard has its own banner). A bind failure RAISES on purpose: the
  ## supervisor reports it as that gateway's error and rolls the previous
  ## instance back, which is what its docstring promises.
  let bindFn = if rig.hooks.openWebhook.isNil: liveWebhookBind
               else: rig.hooks.openWebhook
  rig.webhook = bindFn(rig.hooks.webhookHost, rig.hooks.webhookPort)
  rig.logger(listeningLine(rig.hooks.webhookHost, rig.hooks.webhookPort))
  rig.logger(webhookUrlLine)

proc env*(rig: GatewayRig): Table[string, string] =
  ## The credentials as they are RIGHT NOW (a fresh copy of what the panel
  ## has written). Reads always go through here — see `GatewayHooks.envOf`
  ## for why the rig stores no table of its own.
  rig.hooks.envOf()

proc rigStarter(rig: GatewayRig, key: string): StarterFn =
  ## The supervisor's starter for one gateway: the gateway's own 7d1/7d2
  ## adapter plus what only this wiring can do — build the agent turn the
  ## way `start_in_background` builds its runner (a FRESH one per start),
  ## print the startup lines it prints (a starter stays about the
  ## lifecycle), and bind the webhook socket on whatsapp. `false` is
  ## Python's `None` (not configured, quietly); a raising bind is the
  ## failure the supervisor reports and rolls back.
  result = proc(): bool {.closure.} =
    let turn = rig.hooks.respond(key)
    case key
    of "telegram":
      rig.telegramTurn = turn
      if not telegramStarter(rig.telegram, rig.env(), rig.telegramTurn,
          rig.hooks.telegramHttp, rig.logger)():
        return false
      rig.telegramEmptyPolls = 0    # a fresh poller owes nobody a backoff
      rig.logger(telegramStartingLine)
      rig.logger(posture(parseAllowedIds(
        rig.env().getOrDefault("TELEGRAM_ALLOWED_USER", ""))))
      return true
    of "discord":
      if not discordStarter(rig.discord, rig.env())():
        return false
      rig.discordTurn = turn
      rig.logger(discordStartingLine)
      rig.logger(describePosture(
        parseDiscordIds(rig.env().getOrDefault("DISCORD_ALLOWED_USER", "")),
        parseDiscordIds(rig.env().getOrDefault("DISCORD_ALLOWED_CHANNEL", "")),
        rig.env().getOrDefault("DISCORD_HOME", ""),
        rig.env().getOrDefault("DISCORD_MAX_TURNS_PER_HOUR", "30")))
      return true
    of "whatsapp":
      rig.whatsappTurn = turn
      if not whatsappStarter(rig.whatsapp, rig.env(), rig.whatsappTurn,
          rig.hooks.whatsappHttp, rig.logger)():
        return false
      rig.openWebhook()
      return true
    else:
      return false

proc newGatewayRig*(hooks: GatewayHooks): GatewayRig =
  ## The supervisor `dashboard.py::main` builds: three starters, the
  ## registry's gateway fields, one stop seam — plus the three handles and
  ## the agent turns they answer with. Builds nothing and starts nothing:
  ## `reconcileHook` is the caller (Python reconciles after the port walk,
  ## so a bind failure cannot leave half a dashboard behind).
  result = GatewayRig(hooks: hooks, logger: hooks.loggerOf(),
    telegram: newTelegramLive("telegram"),
    whatsapp: newWhatsappLive("whatsapp"),
    discord: newDiscordLive("discord"),
    discordIdleMs: 0, discordDials: 0, telegramEmptyPolls: 0,
    schedulerAt: 0)
  result.telegramTurn = hooks.respond("telegram")
  result.whatsappTurn = hooks.respond("whatsapp")
  result.discordTurn = hooks.respond("discord")
  result.sup = newSupervisor(
    [("telegram", result.rigStarter("telegram")),
     ("discord", result.rigStarter("discord")),
     ("whatsapp", result.rigStarter("whatsapp"))],
    gatewayEnvFields(), result.stopHook())

proc reconcileHook*(rig: GatewayRig): GatewayHook =
  ## `supervisor.reconcile()` at startup (Python: one call, no keys, so
  ## every known starter). Reports are discarded here on purpose: the panel
  ## reads the handles themselves, and a failed gateway already says so on
  ## its own status line.
  result = proc() {.closure.} =
    var env = rig.env()
    discard rig.sup.reconcile(env, @[], rig.statusSeam())

proc reloadHook*(rig: GatewayRig): GatewayReloadFn =
  ## `_gateway_reloader`: a connections save reconciles the keys it touched
  ## and hands the statuses back, which is where `applyIntegration` turns
  ## a failed start into the save's error and a good one into health.
  result = proc(keys: seq[string]): Table[string, IntegrationStatus] =
    var env = rig.env()
    for key, report in pairs(rig.sup.reconcile(env, keys, rig.statusSeam())):
      result[key] = gatewayReportStatus(report)

proc gatewayStatusFn*(rig: GatewayRig): GatewayStatusFn =
  ## `_gateway_status_provider`: the panel's standing for one key.
  ## `false` is Python's `None` — a key with no handle, which `_status`
  ## then reads as "not proven", so a never-started gateway keeps whatever
  ## the health store says instead of claiming a connection.
  result = proc(key: string): (bool, IntegrationStatus) {.closure.} =
    let (present, report) = supervisorStatus(rig.sup, key, rig.statusSeam())
    if not present:
      return (false, IntegrationStatus())
    (true, gatewayReportStatus(report))

proc shutdownHook*(rig: GatewayRig): GatewayHook =
  ## `supervisor.shutdown()` at exit (`finally:` in Python): stop every
  ## gateway, then leave nothing bound behind.
  result = proc() {.closure.} =
    rig.sup.supervisorShutdown()
    rig.closeWebhook()
    rig.dropGateway()
    rig.closeBrowser()

proc clockOf(rig: GatewayRig): DiscordNowFn =
  ## The injected clock, or wall time — the same default `discordRun` uses,
  ## so the heartbeat cadence and the spend cap are honest in production.
  if rig.hooks.now.isNil:
    result = proc(): float = epochTime()
  else:
    result = rig.hooks.now

proc tickTelegram(rig: GatewayRig): bool =
  ## ONE `getUpdates` cycle between browser requests (Python's poller
  ## thread, one poll). Skipped when the poller is not live: unconfigured,
  ## stopped, or dead on its own token — a handle that reported itself
  ## stopped stays stopped until a `reconcile` restarts it, which is what
  ## PTB's dead poller thread does. Returns whether a TURN ran.
  ##
  ## The counter at the end is the L4 backoff: a poll that ran a turn proves
  ## the bot is not idle, so it starts over at the base cadence; a poll that
  ## found nothing (an empty `result`, a refused stranger, a retryable API
  ## error) is one piece of evidence that this bot has nothing to say. The
  ## window that evidence buys is `telegramIdleWaitMs`, read by the loop.
  if not rig.sup.running.getOrDefault("telegram", false) or
      rig.telegram.stop or not rig.telegram.running:
    return false
  let token = rig.env().getOrDefault("TELEGRAM_BOT_TOKEN", "")
  if token.len == 0:
    return false
  let turns = telegramPoll(rig.telegram, rig.hooks.telegramHttp,
    parseAllowedIds(rig.env().getOrDefault("TELEGRAM_ALLOWED_USER", "")),
    token, rig.telegramTurn, rig.logger, rig.env(),
    gatewayTickPollTimeout)
  if turns > 0:
    rig.telegramEmptyPolls = 0
  else:
    inc rig.telegramEmptyPolls
  result = turns > 0

proc endDiscordSession(rig: GatewayRig) =
  ## A gateway session that ended: the socket goes and the handle stops (so
  ## the panel stops claiming a live bot), then — unless the dial budget is
  ## spent — the handle is re-armed for the next tick's dial. That is the
  ## sequence `discordServe` runs, minus the command's exit.
  ##
  ## The budget counts CONSECUTIVE dials, and a connection that proved
  ## itself (`READY`, a message) resets it: a gateway that worked for an
  ## hour and then dropped must not inherit the debt of the connections
  ## that failed before it.
  discordStopFn(rig.discord)("discord")
  rig.dropGateway()
  if rig.discordDials >= discordDialBudget:
    rig.logger(discordDialBudgetLine)
    rig.discordDials = 0
    return
  if not rig.sup.running.getOrDefault("discord", false):
    return
  discordRearm(rig.discord, rig.env())
  rig.discord.stop = false
  rig.discord.running = true

proc tickDiscord(rig: GatewayRig): bool =
  ## ONE read of the Discord gateway between browser requests.
  ##
  ## Documented choice (the task file asked for it explicitly): the
  ## supervised gateway does NOT call `discordServe`. `discordServe` owns
  ## the socket AND blocks in its reconnect loop for the life of the
  ## process, which is right for `waku discord` and wrong here — a
  ## supervised bot that stops the dashboard from answering its own page is
  ## the one shape this port must not ship. So the dashboard pumps the wire
  ## itself, through the very seams 7d2-1/7d2-2 left open: `DiscordDialFn`
  ## to connect, `receiveDiscordEvent` to read, `discordHandleMessage` to
  ## answer. The step is the switch `discordRun` runs; the loop and the dial
  ## stay in `discord.nim`, which is where a second reader can find them.
  ##
  ## Two policies carried over: a REFUSED dial is reported once and stops
  ## the handle (a connection that never existed must read as stopped, not
  ## as "starting" forever), and a socket quiet for two missed heartbeats
  ## stops the handle too. Returns whether a TURN ran.
  if not rig.sup.running.getOrDefault("discord", false) or rig.discord.stop:
    rig.dropGateway()
    return false
  let token = rig.env().getOrDefault("DISCORD_BOT_TOKEN", "")
  if rig.gateway.isNil:
    inc rig.discordDials
    if rig.discordDials > discordDialBudget:
      rig.logger(discordDialBudgetLine)
      rig.discordDials = 0
      rig.discord.stop = true
      rig.discord.running = false
      rig.discord.ready = false
      closeRunner(rig.discord.runner)
      return false
    let (ok, wire, why) = rig.hooks.discordDial(token)
    if not ok:
      rig.logger(why)
      rig.discord.stop = true
      rig.discord.running = false
      rig.discord.ready = false
      closeRunner(rig.discord.runner)
      return false
    rig.gateway = wire
    rig.discord.running = true
    rig.discordIdleMs = 0
  let clock = rig.clockOf()
  let env = rig.env()
  let event = receiveDiscordEvent(rig.discord, rig.gateway,
    discordTickTimeoutMs)
  # Anything that came off the socket is activity for the OTHER gateways'
  # backoff too (a message, a hello, a heartbeat this loop answers): the
  # telegram counter counts "this bot is idle", and a live Discord
  # conversation is proof it is not. Only `deTimeout` — the transport said
  # nothing at all in the window — leaves it alone.
  if event.kind != deTimeout:
    rig.telegramEmptyPolls = 0
  case event.kind
  of deTimeout:
    rig.discordIdleMs += discordTickTimeoutMs
    # `discordRun` counts idle TICKS at the heartbeat interval; a tick here
    # is milliseconds, so the honest question is "two heartbeats with
    # nothing at all", which is what a dropped socket looks like.
    if rig.discord.heartbeatMs > 0 and
        rig.discordIdleMs > 2 * rig.discord.heartbeatMs:
      rig.logger(discordQuietLine)
      rig.endDiscordSession()
  of deHello:
    rig.discordIdleMs = 0
    discard discordSendJson(rig.gateway,
      discordIdentify(token, rig.discord.intents))
    rig.discord.lastHeartbeat = clock()
    discard discordSendJson(rig.gateway, discordHeartbeat(rig.discord.seq))
  of deHeartbeat:
    rig.discordIdleMs = 0
    rig.discord.lastHeartbeat = clock()
    discard discordSendJson(rig.gateway, discordHeartbeat(rig.discord.seq))
  of deReady, deAck:
    rig.discordIdleMs = 0
    rig.discordDials = 0     # this connection works: the budget is fresh
  of deStopped, deNone:
    rig.discordIdleMs = 0
  of deMessage:
    rig.discordIdleMs = 0
    rig.discordDials = 0
    result = discordHandleMessage(rig.discord, event.message,
      rig.hooks.discordHttp, token,
      parseDiscordIds(env.getOrDefault("DISCORD_ALLOWED_USER", "")),
      parseDiscordIds(env.getOrDefault("DISCORD_ALLOWED_CHANNEL", "")),
      parseRequireMention(env.getOrDefault("DISCORD_REQUIRE_MENTION", "1")),
      rig.discordTurn, rig.logger, clock(), env)
  of deReconnect:
    rig.logger(discordReconnectLine)
    rig.endDiscordSession()
  of deInvalidSession:
    rig.logger(discordReconnectLine & "session invalid (" & event.detail & ")")
    rig.endDiscordSession()
  of deClosed:
    rig.logger(discordSocketClosedLine & event.detail)
    rig.endDiscordSession()

proc gatewayTick*(rig: GatewayRig): bool =
  ## What one pass of the loop does for the gateways Python ran on threads:
  ## the telegram poll, then one step of the Discord gateway. Returns
  ## whether anything was ANSWERED (a turn ran) — the loop uses it to skip
  ## its idle wait, so a burst of messages is drained back-to-back.
  result = tickTelegram(rig) or tickDiscord(rig)

proc telegramIdleWaitMs*(emptyPolls: int): int =
  ## The window an idle pass pays after `emptyPolls` consecutive empty
  ## telegram polls: `dashboardIdleWaitMs` until the bot has said nothing
  ## once, then that wait times `telegramBackoffFactor` per further empty
  ## poll, never more than `telegramBackoffMaxMs`.
  ##
  ## Both ends of the rule live here on purpose. `tickTelegram` maintains
  ## the counter and `multiplexStep` reads the window through this function,
  ## so the cadence is one exported value a test pins, not arithmetic
  ## sprinkled through the loop. The first empty poll keeps the old cadence
  ## because a burst arrives one update at a time: the first silence is not
  ## yet idleness.
  ##
  ## The early return is the overflow guard too. The wait doubles at most
  ## until the cap, so a rig left idle for a week cannot walk an `int` off
  ## the end.
  result = dashboardIdleWaitMs
  if emptyPolls <= 1:
    return
  var ms = dashboardIdleWaitMs
  for _ in 1 ..< emptyPolls:
    if ms >= telegramBackoffMaxMs:
      return telegramBackoffMaxMs
    ms = ms * telegramBackoffFactor
  result = min(ms, telegramBackoffMaxMs)

proc idleWaitMs*(rig: GatewayRig): int =
  ## The window THIS pass's wait pays, read from the rig as it is now — the
  ## same live read `liveSeams` documents for the webhook listener, because
  ## the counter moves while the loop is running and the wait must not be
  ## the window a pass started with.
  telegramIdleWaitMs(rig.telegramEmptyPolls)

# ── the one loop ──────────────────────────────────────────────────────

type
  LoopStepFn* = proc(srv: var DashboardServer): bool {.closure.}
    ## "Serve whatever is waiting on this channel, if anything": `true`
    ## means a request was served. The browser channel takes one connection
    ## and answers it through `serveOne`; the webhook channel takes one and
    ## answers it through whatsapp's door. Both take it through a
    ## `TakeConn`, which is what keeps this loop testable with no socket.
  MultiplexSeams* = object
    ## The three halves of the loop, injected so `multiplexPass` is
    ## pinnable offline: nil means "nothing on this channel", which is what
    ## a dashboard with no webhook and no browser request looks like.
    browser*: LoopStepFn
    webhook*: LoopStepFn
    wait*: proc(timeoutMs: int) {.closure.}
      ## What a pass that found nothing pays before looking again, with the
      ## window it has to pay AS an argument: the loop decides how long (the
      ## idle telegram backoff) and the seam only waits. That split is what
      ## keeps the cadence injectable — a test records the windows instead of
      ## sleeping through them — and it is why the production half is still
      ## `waitForListener` over the two real listeners.

proc takeConn*(listener: Socket): TakeConn =
  ## The dashboard's `TakeConn`: a select-based take, so "nothing waiting
  ## right now" is an answer instead of a park. This is the seam
  ## `serveWhatsapp` documents as "the dashboard injects a select-based
  ## take" — `selectRead` over the listener's descriptor answers in zero
  ## milliseconds and leaves the loop's own wait to bound the idle case.
  result = proc(): (bool, Socket) {.closure.} =
    if listener.isNil:
      return (false, nil)
    var handles: seq[SocketHandle] = @[listener.getFd()]
    if selectRead(handles, 0) == 0:
      return (false, nil)
    var client: Socket
    try:
      listener.accept(client)
    except OSError:
      return (false, nil)   # a client that hung up between the two
    return (true, client)

proc serveWebhookRequest*(rig: GatewayRig, client: Socket) =
  ## ONE Meta webhook request, answered through whatsapp's own door —
  ## verification, signature, the 200-before-the-turn order and the turn
  ## policy all stay in `whatsapp.nim`. A verb that does not parse answers
  ## 404, the shape `serveWhatsapp` itself uses.
  ##
  ## Documented choice: this half of the loop calls `serveWhatsappRequest`,
  ## not `serveWhatsapp`. `serveWhatsapp` is the standalone command's
  ## blocking accept loop — it prints its banner, owns `running` from bind
  ## to exit and only returns when the handle is stopped, so a supervisor
  ## re-entering it per pass would re-print the banner every pass and leave
  ## the panel reading "stopped" between requests. `TakeConn` is still the
  ## seam connections arrive through, so the wire contract stays one thing.
  let req = readWhatsappRequest(client)
  if req.verb.len == 0:
    writeWhatsappResponse(client, 404, "{}")
    return
  let env = rig.env()
  proc write(status: int, body: string) =
    writeWhatsappResponse(client, status, body)
  discard serveWhatsappRequest(req,
    env.getOrDefault("WHATSAPP_VERIFY_TOKEN", ""),
    env.getOrDefault("WHATSAPP_APP_SECRET", ""),
    env.getOrDefault("WHATSAPP_ALLOWED_PHONE", ""),
    env.getOrDefault("WHATSAPP_TOKEN", ""),
    env.getOrDefault("WHATSAPP_PHONE_NUMBER_ID", ""),
    rig.hooks.whatsappHttp, rig.whatsappTurn, rig.logger, env,
    live = rig.whatsapp, write = write)

proc browserStep*(listener: Socket): LoopStepFn =
  ## The browser channel: one accepted connection through `serveOne`,
  ## closed exactly like `defaultServe` closes it (including the swallow —
  ## one bad request must not take the loop down). A WebSocket upgrade
  ## is kept, not closed: `serveOne` registers it in `srv.wsClients`
  ## and returns true, and `multiplexPass` ticks that list once per
  ## pass, so the live `waku dashboard` loop pushes live state the
  ## same way `defaultServe` does.
  let take = takeConn(listener)
  result = proc(srv: var DashboardServer): bool {.closure.} =
    let (got, client) = take()
    if not got:
      return false
    var keep = false
    try:
      keep = serveOne(srv, client, allowWs = true)
    except CatchableError:
      discard
    if not keep:
      try:
        client.close()
      except CatchableError:
        discard
    return true

proc webhookStep*(rig: GatewayRig): LoopStepFn =
  ## The webhook channel: one accepted connection through whatsapp's door,
  ## skipped entirely while no webhook is bound (the row is off).
  result = proc(srv: var DashboardServer): bool {.closure.} =
    if rig.webhook.isNil:
      return false
    let (got, client) = takeConn(rig.webhook)()
    if not got:
      return false
    try:
      rig.serveWebhookRequest(client)
    except CatchableError:
      discard   # a client that hung up mid-request: serve the next one
    try:
      client.close()
    except CatchableError:
      discard
    return true

proc waitForListener*(listeners: seq[Socket],
                      timeoutMs = dashboardIdleWaitMs) =
  ## Block until one of `listeners` has a connection waiting or the window
  ## closes — the bounded wait an idle pass pays, and the one place this
  ## loop blocks at all. `selectRead` prunes the list down to the ready
  ## descriptors, which is exactly the question ("is anyone there?") the
  ## loop asks after a pass found nothing. An empty list sleeps the window:
  ## with no listener bound there is nothing to watch.
  ##
  ## The window grows while an idle bot backs off (`telegramIdleWaitMs`), and
  ## that costs a browser request nothing: the select returns the moment a
  ## descriptor is ready, so the window bounds how often Telegram is asked,
  ## never how long a person waits for their page.
  var handles: seq[SocketHandle] = @[]
  for listener in listeners:
    if not listener.isNil:
      handles.add(listener.getFd())
  if handles.len == 0:
    sleep(timeoutMs)
    return
  discard selectRead(handles, timeoutMs)

proc liveSeams*(srv: var DashboardServer, rig: GatewayRig): MultiplexSeams =
  ## The process's three halves: bind the browser listener (the port walk
  ## already chose a free port, like `defaultServe`), take webhook requests
  ## off the rig's own listener, and wait on both when a pass found
  ## nothing. The wait reads the rig as it is NOW, because a connections
  ## save can bind the webhook listener long after this ran.
  var listener = newSocket()
  listener.setSockOpt(OptReuseAddr, true)
  listener.bindAddr(Port(srv.port), srv.host)
  listener.listen()
  rig.browser = listener
  result = MultiplexSeams(
    browser: browserStep(listener),
    webhook: webhookStep(rig),
    wait: proc(timeoutMs: int) {.closure.} =
      waitForListener(@[listener, rig.webhook], timeoutMs))

proc multiplexPass*(srv: var DashboardServer, rig: GatewayRig,
                     seams: MultiplexSeams): bool =
  ## ONE pass of the loop, in the order the port cares about: the browser
  ## first (a person waiting on the page is served before a gateway asks
  ## its own network), then the webhook, then the gateways. Returns whether
  ## the pass found anything to do.
  ##
  ## A webhook request clears the telegram backoff BEFORE the gateways are
  ## asked, because a message arriving on the webhook is the clearest proof
  ## there is that this person is talking to the bot right now — the empty
  ## poll that follows in the same pass is then the first of a new count.
  result = false
  if not seams.browser.isNil and seams.browser(srv):
    result = true
  if not seams.webhook.isNil and seams.webhook(srv):
    result = true
    rig.telegramEmptyPolls = 0
  if rig.gatewayTick():
    result = true
  # The push clients ride the pass like the gateways do: once per
  # pass, after everything that could have produced a trace event.
  # A tick with no clients registered is a no-op, and the reply
  # cadence is bounded by the idle wait between passes.
  wsTick(srv, nowMonoMs())

proc experimentalOn(env: Table[string, string]): bool =
  ## The experimental switch as the loop reads it. `applySettings` writes
  ## this key into `srv.deps.env` — the same live table the gateway rig
  ## reads — so a save in the panel is the next pass's answer, and the
  ## three spellings are the ones `loadSettings` accepts.
  env.getOrDefault("WAKU_EXPERIMENTAL", "") in ["1", "true", "yes"]

proc schedulerTick(srv: DashboardServer, rig: GatewayRig) =
  ## C2b: the dashboard's half of the ticker. Off, this costs one table
  ## lookup and touches nothing else — no store, no clock, no spawn. On,
  ## it is at most one tick a second, and every line the gate answers (a
  ## fired brief's reply, or the tick's own failure) goes to the log
  ## mirror `you › …` already uses. A store that will not open is one
  ## more log line: this hook must never be why the loop stops.
  let experimental = experimentalOn(srv.deps.env)
  if srv.deps.home.len == 0 or not experimental:
    return
  let now = getTime().toUnix()
  if now <= rig.schedulerAt:
    return
  rig.schedulerAt = now
  var db: DbConn
  try:
    db = connectDb(srv.deps.home)
    for line in tickIfDue(db, experimental, now):
      rig.logger("scheduler · " & line)
  except CatchableError as exc:
    rig.logger("scheduler · tick failed: " & exc.msg)
  finally:
    closeDbQuietly(db)

proc multiplexStep*(srv: var DashboardServer, rig: GatewayRig,
                    seams: MultiplexSeams): bool =
  ## One iteration of `multiplexServe`, including the wait rule: a pass that
  ## found something goes straight round again (a burst of requests or of
  ## queued messages is drained back-to-back), and a pass that found
  ## nothing pays the bounded wait — which is `idleWaitMs`, so the poll
  ## cadence backs off while nothing is happening and returns to the base
  ## cadence the moment something does. Returns whether the pass did
  ## anything — the loop ignores it, a test reads it.
  ##
  ## C2b: the idle half is where a due brief runs, never ahead of a
  ## request that is already waiting. A fired brief blocks this pass while
  ## its worker runs, the same posture `multiplexServe` already accepts for
  ## a gateway turn; the tick is wrapped by `schedulerTick`, so a broken
  ## store or a raising spawn is a log line and the next pass runs.
  if multiplexPass(srv, rig, seams):
    return true
  srv.schedulerTick(rig)
  if not seams.wait.isNil:
    seams.wait(rig.idleWaitMs())
  return false

proc multiplexServe*(srv: var DashboardServer, rig: GatewayRig,
                     seams: MultiplexSeams) =
  ## The accept loop that stands in for Python's `serve_forever()` plus
  ## its three gateway threads. One pass at a time, one thread, no
  ## scheduler: a gateway TURN still blocks the loop while it runs, which
  ## is the posture 8b already accepted for streaming chat turns.
  while true:
    discard multiplexStep(srv, rig, seams)

proc serveFn*(rig: GatewayRig): ServeFn =
  ## The `ServeFn` `runDashboardCmd` is handed: the one loop, with the
  ## process's real sockets bound here and nowhere else.
  result = proc(srv: var DashboardServer) {.closure.} =
    multiplexServe(srv, rig, liveSeams(srv, rig))

proc gatewayAgents*(providers: seq[Provider], settings: Settings,
    dotenvPath: string,
    envOf: proc(): Table[string, string] {.closure.}): GatewayRespondFn =
  ## One agent per supervised gateway, built on its first turn: Python's
  ## `GatewayAgentRunner(_build_agent, session_id=key)` pair, where the
  ## build happens inside the runner's first turn too. Each box owns its own
  ## conversation thread named after the gateway, and Discord gets its own
  ## memory home from `DISCORD_HOME` (the same override
  ## `waku.discord`'s dispatch passes). A build failure raises inside the
  ## turn, where `runGatewayTurn` records it as `message handling` and the
  ## partner gets the shared error reply.
  ##
  ## The key and the home are read through `envOf` when the box is BUILT, so
  ## a key saved in the panel is the key the next gateway turn uses — the
  ## same "the process env is what the gateway reads" shape Python has.
  ##
  ## A call is a START: it builds that gateway's own box, and a restart
  ## builds a fresh one, exactly like Python's `start_in_background` making a
  ## new `GatewayAgentRunner` (new agent, new session thread) every time.
  ## Nothing is cached here — the box lives exactly as long as the turn
  ## closure the supervisor holds.
  result = proc(source: string): RespondFn {.closure.} =
    var s = settings
    let env = envOf()
    if source == "discord":
      let home = env.getOrDefault("DISCORD_HOME", "")
      if home.len > 0:
        s.home = home
    let box = WakuBox(providers: providers, dotenvPath: dotenvPath,
      settings: s, sessionId: source,
      apiKey: env.getOrDefault("WAKU_API_KEY", ""))
    result = proc(text: string): string {.closure.} =
      box.ensureWaku()
      if box.buildError.len > 0:
        raise newException(CatchableError, box.buildError)
      box.waku.graphTurn = bindTriageTurn(box.waku)
      box.waku.respond(text, cli.liveObserver, source, false).reply

proc liveGatewayHooks*(providers: seq[Provider], settings: Settings,
    dotenvPath: string,
    envOf: proc(): Table[string, string] {.closure.}): GatewayHooks =
  ## The process's seams: the real Bot API, Graph API and Discord REST
  ## clients, the real gateway dial, stdout as the terminal mirror, and one
  ## lazy agent per gateway. Only here does a gateway touch the network.
  result = GatewayHooks(
    envOf: envOf,
    logger: nil,   # plain stdout, the default `loggerOf` resolves
    respond: gatewayAgents(providers, settings, dotenvPath, envOf),
    telegramHttp: liveTelegramHttp,
    whatsappHttp: liveWhatsappPost,
    discordHttp: liveDiscordPost,
    discordDial: liveDiscordWire,
    now: nil,      # wall time, the default `clockOf` resolves
    webhookHost: "0.0.0.0",
    webhookPort: whatsappPort)

proc checkDashboardCmd*(providers: seq[Provider], settings: Settings,
                        dotenvPath: string): int =
  ## In-process dashboard entry: build live deps and walk the port with
  ## a free-probe, without touching sockets or serving. Lets `runCommand`
  ## stay embeddable (and the 4e dispatch test green) while the binary
  ## serves for real below.
  try:
    var deps = buildDashboardDeps(providers, settings, dotenvPath)
    discard prepareDashboard(deps, proc(port: int): bool = false)
    return 0
  except CatchableError as exc:
    stderr.writeLine(exc.msg)
    return 1

proc serveDashboardCmd*(providers: seq[Provider], settings: Settings,
                        dotenvPath: string): int =
  ## Process dashboard entry: build, walk past busy ports for real,
  ## print the URL, reconcile the gateways, serve the ONE loop (browser +
  ## webhook + the two polled gateways), shut the gateways down.
  ##
  ## 7d2-3 owns the wiring, and it lives HERE rather than in
  ## `buildDashboardDeps` on purpose: `DashboardDeps` is a flat object
  ## literal every constructor and test fills positionally, so the seams
  ## this unit needs (a supervisor bound to a live env, a serve loop that
  ## pumps it) belong to the process entry, not to the handler bundle. The
  ## in-process `checkDashboardCmd` above therefore validates a dashboard
  ## with no gateway running, exactly like Python's embedders.
  try:
    var deps = buildDashboardDeps(providers, settings, dotenvPath)
    var srv = prepareDashboard(deps)
    # The rig reads the env the panel writes: `srv.deps` is reached through
    # a `var` local (the nested proc captures it by reference), so a save
    # from the connections panel is the next `reconcile`'s input. Building
    # this after `prepareDashboard` is what makes it the SERVER's table
    # rather than the local one the server was copied from — see
    # `GatewayHooks.envOf` for why that distinction is load-bearing.
    proc envLive(): Table[string, string] = srv.deps.env
    # The browser seams were bound to the pre-server box in
    # `buildDashboardDeps`; rebind them against the server's live env
    # table so a Connections save applies to the next browser turn
    # (chat seams rebuild their triage binder per turn), exactly like
    # it does to the next gateway turn.
    if not srv.deps.box.isNil:
      srv.deps.chatFn = liveChatFn(srv.deps.box, envLive)
      srv.deps.chatStreamFn = liveChatStreamFn(srv.deps.box)
      srv.deps.voiceFn = liveVoiceFn(envLive)
    let rig = newGatewayRig(
      liveGatewayHooks(providers, settings, dotenvPath, envLive))
    srv.deps.gatewayStatus = rig.gatewayStatusFn()
    srv.deps.gatewayReload = rig.reloadHook()
    var arenaEnv = initTable[string, string]()
    for k, v in envPairs():
      arenaEnv[k] = v
    let adeps = ArenaDeps(home: settings.home, providers: providers,
      dotenvPath: dotenvPath, apiKey: getEnv("WAKU_API_KEY"),
      fetch: liveSearchFetch, gh: liveGhRun,
      apple: liveAppleSeams(),
      makeExchange: liveStdioFactory(), httpPost: liveHttpPostFn(),
      env: arenaEnv, buildClient: nil, browseFetch: liveBrowseFetch,
      jevPost: liveJevPost, jevKey: getEnv("TYPESAFE_API_KEY"),
      nowUnix: getTime().toUnix())
    srv.deps.raceFn = makeLiveRace(adeps)
    srv.deps.judgeFn = makeLiveJudge(adeps)
    srv.deps.turnJudgeFn = makeLiveTurnJudge(adeps, settings.provider)
    # `srv.deps.skillGraphDraftFn` is already live: `buildDashboardDeps`
    # wired it from the configured provider, because a draft needs nothing
    # but the model call this block's box gives a race (spec S14d).
    srv.deps.memoryRunFn = makeLiveMemoryRun(adeps)
    srv.deps.judgmentRaceFn = makeLiveJudgmentRace(adeps)
    return runDashboardCmd(srv, rig.reconcileHook(), rig.shutdownHook(),
      rig.serveFn())
  except CatchableError as exc:
    stderr.writeLine(exc.msg)
    return 1
