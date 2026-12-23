## The dashboard request handlers: the GET reads dispatch
## (`handleGet`), the POST mutations and SSE streams
## (`handlePost`/`handleStream`), the reveal side effect and
## the route-contract lists they answer from. Moved verbatim
## out of `dashboard.nim` (module-split slice 3, T6);
## `dashboard.nim` imports and re-exports this module so
## `import dashboard` keeps every name it had. The GET-dispatch
## helpers and `turnJudge` that sat above the old 8b banner
## moved with the handlers that solely call them
## (`handleGet`/`handlePost`); `bindHost`/`dashboardPort` went
## to `server.nim` with their only caller, `prepareDashboard`.

import std/json
import std/math
import std/nativesockets
import std/net
import std/os
import std/osproc
import std/strutils
import std/syncio
import std/tables
import std/times

import db_connector/db_sqlite

import ../app
import ../atomicwrite
import ../capability_requests
import ../episodes
import ../arena
import ../catalog
import ../cli
import ../client
import ../db
import ../factstore
import ../gather
import ../github
import ../integrations
import ../observability
import ../observe
import ../memory_admin
import ../memory_arena
import ../session
import ../skills except FetchFn
from ../trace import compose, tracerEvent
import ../triage
import ../turn_evals
import ../wire
import ./deps
import ./static_embed
import ./skills as dashSkills
import ./status

const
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
    ## WebSocket push channel (see `dashboard/server.nim`). The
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
  ## The integrations gate rides here too (INJEXT): CR/LF/NUL in the
  ## name or value raises `ValueError` before the file is touched, so
  ## no caller can inject extra dotenv entries through this writer.
  ## Both call sites stay sane under the raise: `applySettings` only
  ## ever passes `"1"`/`""`, the judgment-key endpoint pre-validates
  ## with `checkJudgmentKey`, and `handlePost`'s catch-all answers any
  ## raise as a 200 `{"error": ...}` before either caller touches its
  ## in-memory env line.
  if path.len == 0:
    return
  if not validDotenvEntry(name, value):
    raise newException(ValueError, "invalid dotenv entry")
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
  # AWRITES (OCR slice 3, W3b): the CR/LF gate above still runs before
  # any file is touched; the write itself is now temp+0600+rename, so
  # a symlink at the dotenv path is replaced (never followed) and a
  # failed write leaves the previous contents whole.
  atomicWriteFile(path, text)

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
    atomicWriteFile(d.home / "SOUL.md", text & "\n")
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
    atomicWriteFile(dest, text.strip() & "\n")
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

proc capabilityClientFor(d: DashboardDeps): LlmClient =
  if not d.capabilityClient.create.isNil:
    return d.capabilityClient
  if d.box.isNil:
    return
  try:
    var s = d.box.settings
    let key = if d.box.apiKey.len > 0: d.box.apiKey
              else: getEnv("WAKU_API_KEY")
    result = clientFor(s, d.box.providers, key, d.box.dotenvPath)
  except CatchableError:
    discard

proc capabilityCheckAction(d: DashboardDeps, payload: JsonNode): JsonNode =
  let requestId = jsonStr(payload.jget("request_id"))
  let ghOn = if not d.box.isNil: d.box.settings.ghTool
             else: not d.ghRun.isNil
  var ghRunner: GhRunner = nil
  if ghOn:
    if not d.ghRun.isNil:
      ghRunner = d.ghRun
    else:
      ghRunner = proc(argv: seq[string]): tuple[ok: bool,
          text: string] {.closure.} =
        liveGhRun(argv)
  let model = if not d.box.isNil and d.box.settings.model.len > 0:
      d.box.settings.model else: d.model
  let seams = CapabilityRequestSeams(ghEnabled: ghOn, ghRun: ghRunner,
    client: capabilityClientFor(d), model: model)
  let outcome = checkCapabilityRequest(d.home, requestId, seams)
  if not outcome.ok:
    return %*{"ok": false, "error": outcome.error,
      "request_id": outcome.requestId}
  %*{"ok": true, "request_id": outcome.requestId,
     "verdict": outcome.verdict, "candidates": outcome.candidates,
     "state": "checked", "published": false,
     "message": "Checked capability request " & outcome.requestId &
       ": verdict " & outcome.verdict & " (" & $outcome.candidates.len &
       " candidates). Nothing was published."}

proc capabilityVerdictOf(doc: JsonNode): string =
  ## The stored duplicate verdict only while the request is still checked.
  if doc.jget("state").getStr("draft") != "checked":
    return ""
  let dedupe = doc.jget("dedupe")
  if dedupe.kind == JObject:
    return dedupe.jget("verdict").getStr()
  ""

proc capabilitySeamsFor(d: DashboardDeps): CapabilityRequestSeams =
  ## The same seam policy as `capability_check`: gh is enabled when box
  ## settings say so, or when a test injected a runner without a box.
  let ghOn = if not d.box.isNil: d.box.settings.ghTool
             else: not d.ghRun.isNil
  result.ghEnabled = ghOn
  result.ghRun = d.ghRun

proc capabilityListAction(d: DashboardDeps): JsonNode =
  let listed = listCapabilityRequests(d.home)
  if not listed.ok:
    return %*{"ok": false, "error": listed.error}
  var requests = newJArray()
  for doc in listed.docs:
    var item = copy(doc)
    item["request_id"] = %doc.jget("request_id").getStr()
    item["state"] = %doc.jget("state").getStr("draft")
    item["title"] = %doc.jget("title").getStr()
    item["target_repo"] = %doc.jget("target_repo").getStr()
    item["verdict"] = %capabilityVerdictOf(doc)
    item["url"] = %publishedUrl(doc)
    requests.add(item)
  %*{"ok": true, "requests": requests}

proc capabilityPublishAction(d: DashboardDeps, payload: JsonNode): JsonNode =
  let requestId = jsonStr(payload.jget("request_id"))
  let confirmNode = payload.jget("confirm")
  if confirmNode.kind != JBool or not confirmNode.getBool():
    return %*{"ok": false,
      "error": "Publication requires explicit confirmation from the review dialog. Nothing was sent.",
      "request_id": requestId}
  let titleNode = payload.jget("expected_title")
  let bodyNode = payload.jget("expected_body")
  let targetNode = payload.jget("expected_target")
  if titleNode.kind != JString or bodyNode.kind != JString or
      targetNode.kind != JString:
    return %*{"ok": false, "request_id": requestId,
      "error": "Publication requires string preview fields expected_title, expected_body and expected_target. Nothing was sent."}
  let repoOverride = jsonStr(payload.jget("repo")).strip()
  let loaded = loadCapabilityRequest(d.home, requestId)
  if not loaded.ok:
    return %*{"ok": false, "request_id": requestId,
      "error": "Capability request '" & requestId &
        "' changed since it was previewed. Nothing was sent."}
  let storedDoc = loaded.doc
  let storedTarget = storedDoc.jget("target_repo").getStr()
  let effectiveTarget = if repoOverride.len > 0: repoOverride else: storedTarget
  if titleNode.getStr() != storedDoc.jget("title").getStr() or
      bodyNode.getStr() != storedDoc.jget("issue_body").getStr() or
      targetNode.getStr() != effectiveTarget:
    return %*{"ok": false, "request_id": requestId,
      "error": "Capability request '" & requestId &
        "' changed since it was previewed. Nothing was sent."}
  var seams = capabilitySeamsFor(d)
  seams.confirm = proc(): bool = true
  let opts = CapabilityPublishOpts(
    allowUnchecked: jsonBool(payload.jget("allow_unchecked")),
    allowDuplicate: jsonBool(payload.jget("allow_duplicate")),
    repoOverride: repoOverride,
    source: "dashboard")
  let outcome = publishCapabilityRequest(d.home, requestId, opts, seams)
  if not outcome.ok:
    var node = %*{"ok": false, "error": outcome.error, "request_id": requestId}
    if outcome.publishUnknown:
      node["publish_unknown"] = %true
      node["state"] = %"publish_unknown"
    elif not outcome.doc.isNil and outcome.doc.kind == JObject:
      let state = outcome.doc.jget("state").getStr()
      if state.len > 0:
        node["state"] = %state
    return node
  if outcome.cancelled:
    return %*{"ok": false,
      "error": "Publication was cancelled. Nothing was sent.",
      "request_id": requestId}
  if outcome.alreadyPublished:
    return %*{"ok": true, "request_id": requestId, "url": outcome.url,
      "already_published": true, "state": "published", "published": true,
      "message": "Capability request '" & requestId &
        "' is already published: " & outcome.url & ". Nothing was sent."}
  %*{"ok": true, "request_id": requestId, "url": outcome.url,
     "already_published": false, "state": "published", "published": true,
     "message": "Published capability request '" & requestId & "': " &
       outcome.url}

proc capabilityReconcileAction(d: DashboardDeps, payload: JsonNode): JsonNode =
  let requestId = jsonStr(payload.jget("request_id"))
  let seams = capabilitySeamsFor(d)
  let outcome = reconcileCapabilityRequest(d.home, requestId, seams)
  if not outcome.ok:
    var node = %*{"ok": false, "error": outcome.error, "request_id": requestId}
    if outcome.matches > 0:
      node["matches"] = %outcome.matches
    return node
  %*{"ok": true, "request_id": requestId, "url": outcome.url,
     "state": "published", "published": true,
     "message": "Reconciled capability request '" & requestId &
       "': published " & outcome.url}

proc capabilityResolveAction(d: DashboardDeps, payload: JsonNode): JsonNode =
  let requestId = jsonStr(payload.jget("request_id"))
  let url = jsonStr(payload.jget("url"))
  let notCreated = jsonBool(payload.jget("not_created"))
  let outcome = resolveCapabilityRequest(d.home, requestId, url, notCreated)
  if not outcome.ok:
    return %*{"ok": false, "error": outcome.error, "request_id": requestId}
  if notCreated:
    return %*{"ok": true, "request_id": requestId, "url": "",
      "state": "draft", "published": false, "not_created": true,
      "message": "Resolved capability request '" & requestId &
        "': not created (state draft)."}
  %*{"ok": true, "request_id": requestId, "url": outcome.url,
     "state": "published", "published": true, "not_created": false,
     "message": "Resolved capability request '" & requestId &
       "': published " & outcome.url}

proc capabilityRejectAction(d: DashboardDeps, payload: JsonNode): JsonNode =
  let requestId = jsonStr(payload.jget("request_id"))
  let outcome = rejectCapabilityRequest(d.home, requestId)
  if not outcome.ok:
    return %*{"ok": false, "error": outcome.error, "request_id": requestId}
  let message = if outcome.changed: "Rejected " & requestId & "."
                else: "Capability request '" & requestId & "' is already rejected."
  %*{"ok": true, "request_id": requestId, "state": "rejected",
     "changed": outcome.changed, "message": message}

proc sessionAction*(d: DashboardDeps, payload: JsonNode): JsonNode =
  ## Port of `session_action`. `history` is a direct db read (safe to
  ## poll live — it never touches the agent). `new`/`switch` mutate the
  ## live session, so they delegate to the injected `sessionFn` (the
  ## browser-agent lock pattern as a seam); without one, `new` still
  ## mints a dated thread and `switch` loads its history read-only.
  let action = jsonStr(payload.jget("action"))
  if action == "capability_check":
    return capabilityCheckAction(d, payload)
  if action == "capability_list":
    return capabilityListAction(d)
  if action == "capability_publish":
    return capabilityPublishAction(d, payload)
  if action == "capability_reconcile":
    return capabilityReconcileAction(d, payload)
  if action == "capability_resolve":
    return capabilityResolveAction(d, payload)
  if action == "capability_reject":
    return capabilityRejectAction(d, payload)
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

