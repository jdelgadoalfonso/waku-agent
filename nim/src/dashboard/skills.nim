## Skill authoring behind the memory route: the `SKILL.md`
## frontmatter gate, drafting a skill graph from a skill doc
## (`skillGraphPropose`), and installing it (`skillGraphApprove`:
## compile, hot-register, rehearse), plus forking a bundled skill
## into the home. Moved verbatim out of `dashboard.nim`
## (module-split slice 2, T4); `dashboard.nim` imports and
## re-exports this module so `import dashboard` keeps every name
## it had.

import std/json
import std/os
import std/sequtils
import std/strutils
import std/syncio

import ../app
import ../client
import ../github
import ../gitlab
import ../graph/hostfns
import ../graph/plugins
import ../graph/skilldistill
import ../graph/skillgraph
import ../graph/skillinstall
import ../memory_admin
import ../memory_live
import ../observability
import ../search
import ../skills except FetchFn
import ../tools
import ../wire
import ../worker_plugin
import ../workers
from ../graph/engine import describe
from ../graph/registry import pluginGraph, registerPluginGraph
import ./deps

proc validSkillDoc*(text: string): bool =
  ## The `save_skill` frontmatter gate: a `---` block carrying `name:`
  ## and `description:`, mirroring `_parse_text` returning non-None.
  let lines = text.strip().splitLines()
  if lines.len < 3 or lines[0].strip() != "---":
    return false
  var close = -1
  for i in 1 ..< lines.len:
    if lines[i].strip() == "---":
      close = i
      break
  if close < 1:
    return false
  var hasName = false
  var hasDesc = false
  for line in lines[1 ..< close]:
    let t = line.strip().toLowerAscii()
    if t.startsWith("name:"):
      hasName = true
    if t.startsWith("description:"):
      hasDesc = true
  hasName and hasDesc

const skillGraphDraftPromptHead* = """You draft a Waku skill graph: a JSON
manifest that a fixed Nim template compiles into a plugin.

Answer with ONE JSON object and nothing else — no prose, no code fence.

The manifest:
- "name": the skill slug, lowercase with hyphens.
- "abi": 1
- "nodes": a non-empty array. Execution starts at the first node, every
  node must be reachable from it, and a cycle is refused.
- "tasks": OPTIONAL, a few short tags (up to 4 recommended) the assistant matches a request
  against when it picks a worker, like ["research", "brief"] or
  ["inbox", "triage"]. Copy the skill's own `tasks:` frontmatter when it
  declares one; omit the key when the skill has no clear tag — a skill
  without tasks stays always available, which is never an error.

A node:
- "name": unique in the graph.
- "kind": "llm", "router" or "tool".
- "inKeys": the state keys this node reads.
- "outKey": the state key this node writes, or "" for none; a tool node MUST declare a non-empty one.
- "needs": a router MUST declare ["llm"]; a tool node MUST declare
  ["tool"] and must not declare "llm"; an llm node must not declare "tool".
- "prompt": llm nodes only, a plain string. Every {{key}} placeholder in
  it must be one of that node's inKeys.
- "tool": tool nodes only, one of """

const skillGraphDraftPromptTail* = """ — the read-only worker tools. "args":
  an object whose string values may carry {{key}} placeholders over
  the node's inKeys; the tool result lands in the node's outKey.

An llm node flows to the next node in the array. A router branches and
must carry a non-empty "routes" array of {"label", "dst"} objects: the
label is unique inside the node, the dst is a node name or "END". A route
may add "when": {"key", "op", "value"} with op one of "len_gt",
"len_lt" (integer value), "eq", "contains" (string value;
contains matches a whole word, case-insensitively). Routes are
tried in declaration order and the first match wins. A route may omit
"when" only as the single last route: it is then an
unconditional catch-all — a message matching no earlier route takes it
deterministically and no model call is consulted. When every route
carries a "when" and none matches, a model call picks one of the
declared labels — which is why the router needs "llm".

"message" (what the user typed) and "mem_text" (recalled memory) are
always readable. Every other key a node reads must be the outKey of a node
that runs before it. A graph has to be able to answer: end it with an llm
node, or give an llm node outKey "reply" — that is what the plugin answers
with, so a graph that ends in a router answers nothing and is refused.

The skill to compile:
"""

proc skillGraphDraftPrompt*(): string =
  ## What `skill_graph_propose` asks the model for. It describes what
  ## compilation accepts — the validator's schema (kinds, needs, route
  ## conditions, data flow), the optional `tasks` tags the approved card
  ## carries, plus the `reply` the last llm node has to write — because a
  ## prompt that contradicts the validator only wastes the human's time on
  ## a draft that cannot compile. A field the prompt never names is a field
  ## the model never emits, which is why `tasks` is listed here even though
  ## it is optional. The tool names are derived from `skillToolNames`
  ## (S16) — the same list the validator refuses against, so the prompt
  ## can never offer a tool compilation rejects, nor hide one it accepts.
  result = skillGraphDraftPromptHead &
    skillToolNames.mapIt("\"" & it & "\"").join(", ") &
    skillGraphDraftPromptTail

proc skillGraphSlugError(slug: string): string =
  ## Why `slug` cannot name a skill folder, or "" when it can: one plain
  ## path part under `<home>/skills`, the same rule `save_skill` enforces
  ## on the file it writes.
  if slug.len == 0:
    return "a skill slug (the folder name under skills/) is required"
  if slug != lastPathPart(slug) or slug in [".", ".."]:
    return "a skill slug is one folder name under skills/, not a path: '" &
      slug & "'"

proc firstJsonObject*(text: string): string =
  ## The first balanced {...} span in `text`, string- and
  ## escape-aware, or the whole text when there is no opening brace
  ## (the caller's parse then fails honestly). Models wrap drafts
  ## in fences and prose despite instructions, and prose after the
  ## object may itself carry braces; a first-to-last slice would
  ## swallow them and die at EOF before the real end.
  let openAt = text.find('{')
  if openAt < 0:
    return text
  var depth = 0
  var inString = false
  var escaped = false
  for i in openAt ..< text.len:
    let c = text[i]
    if inString:
      if escaped:
        escaped = false
      elif c == '\\':
        escaped = true
      elif c == '"':
        inString = false
      continue
    case c
    of '"':
      inString = true
    of '{':
      inc depth
    of '}':
      dec depth
      if depth == 0:
        return text[openAt .. i]
    else:
      discard
  text[openAt .. ^1]

proc skillBodyOf(doc: string): string =
  ## The SKILL.md body with the frontmatter block removed, or the whole
  ## document when it carries none. The skeleton's prompt is built from
  ## the body only: frontmatter is card data, not instructions.
  if doc.startsWith("---\n"):
    let close = doc.find("\n---\n", 4)
    if close >= 0:
      return doc[close + 5 .. ^1].strip()
  doc.strip()

proc derivedSkillName(slug, skillDoc: string): string =
  ## The manifest name a draft must carry (S1): the frontmatter `name`,
  ## or the folder slug when the skill declares none. Derived here,
  ## never taken from the model's answer.
  let n = frontmatterValue(frontmatterOf(skillDoc), "name")
  if n.len > 0: n else: slug

proc skillSkeletonManifest*(slug, skillDoc: string): JsonNode =
  ## The deterministic fallback graph (S2): one llm node reading
  ## `message`, writing `reply`, prompt built from the skill body plus
  ## the user request. Name, abi and tasks come from the frontmatter
  ## (S1) — this graph needs zero model calls and always validates for
  ## a readable skill, so propose can fall back to it instead of
  ## answering with an error when a draft cannot be salvaged (S4).
  var promptText = skillBodyOf(skillDoc)
  if promptText.len == 0:
    promptText = frontmatterValue(frontmatterOf(skillDoc), "description")
  if promptText.len == 0:
    promptText = "Follow the skill instructions."
  if "{{message}}" notin promptText:
    promptText.add("\n\nUser request: {{message}}")
  result = %*{"name": derivedSkillName(slug, skillDoc), "abi": 1, "nodes": [
    {"name": "answer", "kind": "llm", "inKeys": ["message"],
     "outKey": "reply", "needs": ["llm"], "prompt": promptText}]}
  let parsed = skillTasks(frontmatterOf(skillDoc))
  if parsed.ok and parsed.items.len > 0:
    result["tasks"] = %parsed.items

proc injectSkillFacts(graph: var JsonNode, name: string,
                      tasks: seq[string]): bool =
  ## Overwrite the derived facts (S1) on a parsed draft: `name`, `abi`
  ## and `tasks` always come from the frontmatter, so a model that
  ## invents tasks or renames the skill cannot smuggle either past
  ## propose (approve's strict equality stays as the assert behind it).
  ## Returns true when anything changed — the caller then re-serializes
  ## instead of returning the model's verbatim slice.
  if graph.jget("name").getStr() != name:
    graph["name"] = %name
    result = true
  if graph.jget("abi").kind != JInt or graph.jget("abi").getInt() != 1:
    graph["abi"] = %1
    result = true
  if tasks.len == 0:
    if graph.hasKey("tasks"):
      graph.delete("tasks")
      result = true
  else:
    var current: seq[string] = @[]
    let arr = graph.jget("tasks")
    if arr.kind == JArray:
      for item in items(arr):
        current.add(item.getStr())
    if current != tasks:
      graph["tasks"] = %tasks
      result = true

proc skillRedraftPrompt(skillDoc: string, reasons: seq[string]): string =
  ## The bounded-redraft prompt (S4): the original ask, the validator's
  ## named reasons, and the skill again — the model fixes its own draft
  ## against the reasons instead of the human re-pressing Propose and
  ## hoping for a different roll.
  result = skillGraphDraftPrompt() & skillDoc &
    "\n\nYour previous draft was refused by the validator. Fix these " &
    "problems and answer with ONE JSON object and nothing else:\n"
  for reason in reasons:
    result.add("- " & reason & "\n")

proc skillGraphPropose*(d: DashboardDeps, payload: JsonNode): JsonNode =
  ## S14a: draft a skill graph from `<home>/skills/<slug>/SKILL.md`.
  ## S11: a distilled manifest from this skill's own successful
  ## executions (consensus over stamped traces) is tried first and
  ## needs no model at all; failing that, the model writes the
  ## graph and `skillGraphProblems` — the same boundary compilation
  ## runs — decides whether the draft is shown; its named reasons
  ## feed a bounded redraft (S4), and a draft that still refuses
  ## falls back to the deterministic skeleton.
  ## Nothing here compiles or writes a plugin: the plugin comes from
  ## `skill_graph_approve` and the JSON a human submitted there.
  let slug = jsonStr(payload.jget("skill")).strip()
  let why = skillGraphSlugError(slug)
  if why.len > 0:
    return %*{"ok": false, "error": why}
  let doc = absolutePath(d.home) / "skills" / slug / "SKILL.md"
  if not fileExists(doc):
    return %*{"ok": false, "error": "no skill named '" & slug &
      "' in this home: there is no " & doc}
  # Read outside the call: a SKILL.md that cannot be read is not a model
  # failure, and it must not be reported as one.
  let skillDoc = readFile(doc)
  # S4: skeleton first, model second. The deterministic skeleton is
  # built before any model call, the draft's derived facts are
  # overwritten from the frontmatter (S1), and validator reasons feed
  # a bounded redraft (initial attempt + 2). A backend failure still
  # errors honestly — that is not a draft problem — but an empty,
  # unparseable or still-refused draft falls back to the skeleton
  # instead of leaving the human with nothing to review.
  let skeleton = skillSkeletonManifest(slug, skillDoc)
  let derivedName = derivedSkillName(slug, skillDoc)
  let parsedTasks = skillTasks(frontmatterOf(skillDoc))
  let derivedTasks = if parsedTasks.ok: parsedTasks.items else: @[]
  # S11: distilled first. Successful executions of this exact body,
  # attributed by their S8 stamps in the cached traces, vote a
  # consensus down to a manifest (S10) with zero model calls —
  # observed behavior beats an invented draft, and it answers even
  # with no backend wired. No valid distilled manifest falls
  # through to the skeleton/model flow below unchanged.
  let distilledBody = skillBodyOf(skillDoc)
  let (distilledOk, distilled0, _) = distilledManifestFor(
    (cachedTraceEvents(d.home)).events,
    stampName = slug, manifestName = derivedName,
    bodyHash = fnv1a64Hex(distilledBody), tasks = derivedTasks,
    prompts = skillBodySections(distilledBody))
  var distilled = distilled0
  if distilledOk:
    discard injectSkillFacts(distilled, derivedName, derivedTasks)
    if skillGraphProblems(distilled).len == 0:
      return %*{"ok": true, "skill": slug, "graph": $distilled,
        "draft_source": "distilled"}
  if d.skillGraphDraftFn.isNil:
    return %*{"ok": false, "error": "no model backend is wired in the Nim " &
      "port — the graph draft behind \"Propose a graph\" is not connected " &
      "in this process"}
  # `small_model or model`, like the judge's `judge_client`: a home with
  # no small model still drafts with the model every turn already uses.
  let model = if d.smallModel.len > 0: d.smallModel else: d.model
  var promptText = skillGraphDraftPrompt() & skillDoc
  for attempt in 0 ..< 3:
    var answer: JsonNode
    try:
      answer = d.skillGraphDraftFn(promptText, model)
    except CatchableError as exc:
      return %*{"ok": false, "error": "the graph draft failed: " &
        errorText(exc)}
    let draft = jsonStr(answer.jget("text"))
    if draft.strip().len == 0:
      break
    # Models wrap the JSON in fences or prose despite instructions
    # (live free-model drafts did): extract the first balanced
    # {...} span (string-aware, so prose braces after the object do
    # not poison the parse).
    let objectText = firstJsonObject(draft)
    var graph: JsonNode
    try:
      graph = parseJson(objectText)
    except JsonParsingError as exc:
      promptText = skillRedraftPrompt(skillDoc,
        @["the draft is not JSON: " & exc.msg])
      continue
    let changed = injectSkillFacts(graph, derivedName, derivedTasks)
    let problems = skillGraphProblems(graph)
    if problems.len == 0:
      # Unchanged drafts travel back as extracted — a verbatim slice
      # of what the model wrote, never re-serialized: the human
      # reviews that text, and `approve` compiles that text (its
      # strict parse would die on the fence/prose wrapper the
      # extraction removed). A draft whose derived facts had to be
      # corrected travels re-serialized instead, saying so honestly.
      return %*{"ok": true, "skill": slug,
        "graph": (if changed: $graph else: objectText)}
    promptText = skillRedraftPrompt(skillDoc, problems)
  try:
    discard validateSkillGraph(skeleton)
  except SkillGraphError as exc:
    return %*{"ok": false, "error": "the deterministic skeleton for '" &
      slug & "' does not validate: " & exc.msg}
  %*{"ok": true, "skill": slug, "graph": $skeleton,
    "draft_source": "skeleton"}

proc skillGraphInstallFailure(message: string): JsonNode =
  ## The approve failure shape: the same keys a success carries, so the
  ## frontend reads one shape, with no plugin path because nothing was
  ## installed.
  %*{"ok": false, "plugin_path": "", "compiled": false, "replaced": false,
     "error": message}

proc hotRegisterSkillGraph*(manifest: JsonNode): string =
  ## S22: describe-and-register a freshly approved skill graph without
  ## loading its library, so the Graph tab lists it with no restart.
  ## Returns "" when the chart now lists the skill — a fresh registration
  ## or an already-running name — else the reason, and the caller treats
  ## any reason as fail-open: the install already succeeded, the chart
  ## just doesn't list it yet.
  ##
  ## Only a missing name is ever added: a replaced skill keeps showing
  ## the running code until a restart (process lifetime, S15d), and
  ## showing the new shape over old code would be the lie this registry
  ## exists to avoid. The shell plugin below is describe-only — its run
  ## closures would call into a nil library — and nothing executes from
  ## the registry: it stores describe payloads, never runnables. This
  ## proc itself still loads no library; the caller
  ## (`skillGraphApprove`) additionally loads the installed plugin
  ## into the parent registry (`loadApprovedSkillPlugin`), because a
  ## chart alone never satisfies the triage offer gate. Worker turns
  ## keep loading the real library per call through
  ## `pluginRunHeadless` in the child.
  let mname = jsonStr(manifest.jget("name"))
  if mname.len == 0:
    return "the approved graph has no name"
  let name = pluginGraphPrefix & mname
  if not pluginGraph(name).isNil:
    return ""
  var decls: seq[PluginNodeDecl]
  try:
    decls = manifestDecls(manifest, "skill graph '" & mname & "'")
    let g = buildPluginGraph(LoadedPlugin(name: mname, nodes: decls), decls)
    registerPluginGraph(name, g.describe())
  except CatchableError as exc:
    return exc.msg
  return ""

proc loadApprovedSkillPlugin(d: DashboardDeps) =
  ## Load the installed plugins into the parent process registry after
  ## an approve, so the triage offer gate (`pluginWorkerNames` ->
  ## `findLoadedPlugin`) accepts the fresh skill on the next turn with
  ## no restart and no agent rebuild. `hotRegisterSkillGraph` alone
  ## charts the skill; only a loaded manifest makes it offerable.
  ##
  ## The host table mirrors the two load sites that already exist: a
  ## built box loads through its real table (`ensureWaku`'s call),
  ## never a throwaway — a throwaway would install an empty-tools
  ## process scope over the agent's live one. A box not built yet
  ## loads through a throwaway table, exactly like
  ## `warmPluginGraphs`: `ensureWaku` later installs the real scope
  ## and its own `loadPluginGraphs` dedups by path, so the plugin is
  ## never initialised twice. `warmedPluginDirs` is deliberately
  ## untouched: warming keeps its own once-per-dir gate either way,
  ## and its later call dedups by path over what landed here.
  ##
  ## Fail-open like the loader: `loadPluginGraphs` already logs each
  ## bad file to stderr and never raises for one, and the guard here
  ## means a loader hiccup can never fail an install that succeeded.
  ## A replaced `.so` keeps serving the running library until
  ## restart: the by-path dedup returns the already-loaded plugin,
  ## which is also what keeps the chart honest (see
  ## `hotRegisterSkillGraph`).
  try:
    if not d.box.isNil and d.box.built:
      # A build that failed before its host table landed has nothing
      # real to load through; `hostFns` nil is that marker (a bare
      # `newWaku` in a test is the same shape).
      if not d.box.waku.hostFns.isNil:
        discard loadPluginGraphs(pluginDir(d.home),
          addr d.box.waku.hostFns[])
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
    discard loadPluginGraphs(pluginDir(d.home), addr table[])
  except CatchableError as exc:
    stderr.writeLine("(skill-graph) plugin load skipped: " & exc.msg)

proc rehearsalClientFor(d: DashboardDeps): LlmClient =
  ## S6 client resolution, mirroring `loadApprovedSkillPlugin`: the
  ## injected seam wins, else the box's own settings build a real
  ## client, else nil — rehearsal is skipped, never faked, when there
  ## is nothing honest to rehearse with.
  if not d.rehearsalClient.create.isNil:
    return d.rehearsalClient
  if d.box.isNil:
    return
  try:
    var s = d.box.settings
    let key = if d.box.apiKey.len > 0: d.box.apiKey
              else: getEnv("WAKU_API_KEY")
    result = clientFor(s, d.box.providers, key, d.box.dotenvPath)
  except CatchableError:
    discard

proc rehearseInstalledSkill(d: DashboardDeps, name: string):
    tuple[attempted: bool, reason: string] =
  ## S6: run the freshly installed plugin headless once on a fixed
  ## sample message. `attempted` false means no client was available
  ## (fail-open skip); `reason` non-empty means a real run produced
  ## no answer — the compiled skill would say nothing on every turn,
  ## so approve refuses it instead of installing a mute plugin.
  let client = rehearsalClientFor(d)
  if client.create.isNil:
    return (false, "")
  try:
    # S9: a rehearsed tool node must see the same gmail gate the
    # worker path will — the box settings' opt-in, never a default-on.
    # S16: the same binding carries the box settings, the live
    # bundled dirs, and MCP presence derived parent-side from the
    # box's already-connected registry (built with the live MCP
    # tools) — filtered to the brain tool name: presence for
    # `self_inventory` and, S19, the callable search tool itself.
    # Nothing connects to an MCP server here; with no box
    # there is no connected registry, so presence is explicitly
    # empty rather than guessed.
    let gmailOn = if d.box.isNil: false else: d.box.settings.gmail
    # S21: same derivation for the gh gate — box settings only,
    # never a default-on; the runner seam defaults live.
    let ghOn = if d.box.isNil: false else: d.box.settings.ghTool
    let ghRepo = if d.box.isNil: "" else: d.box.settings.ghRepo
    # The live adapters are plain nimcall procs; wrap them in typed
    # closures so the seam variables unify under every compiler
    # (nimble build rejects the mixed-convention if-expression).
    let ghRunner: GhRunner = if d.ghRun.isNil:
      (proc(argv: seq[string]): tuple[ok: bool, text: string] {.closure.} =
        liveGhRun(argv)) else: d.ghRun
    let glGet: GitlabGetFn = if d.gitlabGet.isNil:
      (proc(url, token: string): tuple[ok: bool, status: int,
          text: string] {.closure.} = liveGitlabGet(url, token))
      else: d.gitlabGet
    let brFetch: BrowseFetchFn = if d.browseFetch.isNil:
      (proc(url, meth, body, agent, cookie: string): tuple[ok: bool,
          text: string, setCookies: seq[string], status: int,
          location: string] {.closure.} =
        liveBrowseFetch(url, meth, body, agent, cookie))
      else: d.browseFetch
    let invSettings = if d.box.isNil: Settings() else: d.box.settings
    let mcpPresence = if d.box.isNil: @[]
      else: d.box.waku.tools.tools.filterIt(it.name == "engram_mem_search")
    let state = pluginRunHeadless(d.home, name, "rehearse", d.model, "",
      client, gmailEnabled = gmailOn, settings = invSettings,
      mcpTools = mcpPresence, bundled = bundledSkillDirs(),
      ghEnabled = ghOn, ghRun = ghRunner, ghRepo = ghRepo,
      gitlabGet = glGet, browseFetch = brFetch)
    if state.jget("reply").getStr().strip().len == 0:
      return (true, "the rehearsal run answered nothing")
  except CatchableError as exc:
    return (true, errorText(exc))
  (true, "")

proc skillGraphApprove*(d: DashboardDeps, payload: JsonNode): JsonNode =
  ## S14b: compile and install exactly the graph JSON the human submitted,
  ## and say whether a compile happened and whether an existing plugin was
  ## replaced. No model is consulted — there is no draft to regenerate,
  ## repair or default here — and both validator calls (this one and the
  ## one inside the install) read the same node, so neither can pass a
  ## graph the other refuses. A refused graph compiles nothing.
  let raw = jsonStr(payload.jget("graph")).strip()
  if raw.len == 0:
    return skillGraphInstallFailure(
      "skill_graph_approve needs the graph JSON the human approved")
  var manifest: JsonNode
  try:
    manifest = parseJson(raw)
  except JsonParsingError as exc:
    return skillGraphInstallFailure(
      "the submitted graph is not JSON: " & exc.msg)
  var graph: SkillGraph
  try:
    graph = validateSkillGraph(manifest)
  except SkillGraphError as exc:
    return skillGraphInstallFailure(exc.msg)
  # Strict tasks equality: the manifest is what the loader trusts, so a
  # manifest whose tasks differ from the skill's own frontmatter is
  # refused here instead of silently changing routing. Absent in both
  # is equal; a missing SKILL.md has no baseline and stays fail-open.
  let slugName = manifest.jget("name").getStr()
  let skillDocPath = absolutePath(d.home) / "skills" / slugName / "SKILL.md"
  if fileExists(skillDocPath):
    var skillText = ""
    try:
      skillText = readFile(skillDocPath)
    except IOError as exc:
      return skillGraphInstallFailure(
        "cannot read skill '" & slugName & "': " & exc.msg)
    let parsed = skillTasks(frontmatterOf(skillText))
    if not parsed.ok:
      return skillGraphInstallFailure("skill '" & slugName &
        "' frontmatter tasks are invalid: fix tasks: in SKILL.md")
    if parsed.items != graph.tasks:
      return skillGraphInstallFailure("skill '" & slugName &
        "' tasks mismatch: frontmatter [" & parsed.items.join(", ") &
        "] != manifest [" & graph.tasks.join(", ") &
        "] — copy the skill's own tasks: frontmatter when it declares one")
  # Scratch lives under the home, beside `skills-compiled`: a compile's
  # work directory is allocated per call, so two approvals never share a
  # source or an output path.
  let installed = installCompiledSkill(manifest, d.home,
    d.home / "skills-build")
  if not installed.ok:
    return skillGraphInstallFailure(installed.error)
  # S6 rehearsal: the installed plugin runs once, headless, on a fixed
  # sample message before the approve counts as installed. A run that
  # answers nothing (or raises) refuses the install: the plugin file
  # and its provenance marker come back out, so no mute skill is left
  # installed for triage to offer. No client → skipped, logged.
  let rehearsal = rehearseInstalledSkill(d, slugName)
  if rehearsal.attempted and rehearsal.reason.len > 0:
    try:
      removeFile(installed.soPath)
      removeFile(installMarkerPath(pluginDir(d.home), slugName))
    except IOError, OSError:
      discard
    return skillGraphInstallFailure("rehearsal failed for skill '" &
      slugName & "': " & rehearsal.reason &
      " — the install was refused")
  if not rehearsal.attempted:
    stderr.writeLine("(skill-graph) rehearsal skipped for '" & slugName &
      "': no client available")
  # S22, hot and fail-open: the fresh skill lists on the Graph tab with
  # no restart (chart registration), and loads into the parent plugin
  # registry so the triage gate offers it on the next turn — a chart
  # alone never satisfied `findLoadedPlugin`. A replaced skill keeps
  # showing and running the old code until a restart: both steps only
  # ever add, or return by path, what is already running.
  let regErr = hotRegisterSkillGraph(manifest)
  if regErr.len > 0:
    stderr.writeLine("(skill-graph) chart registration skipped: " & regErr)
  loadApprovedSkillPlugin(d)
  %*{"ok": true, "plugin_path": installed.soPath,
     "compiled": installed.recentlyCompiled, "replaced": installed.replaced,
     "error": ""}

type ForkSkillResult* = object
  ok*: bool
  path*: string   ## home-relative dest of the fork, set when ok
  error*: string
proc forkBundledSkill*(home: string, bundled: seq[string],
    slug: string): ForkSkillResult =
  ## S20: copy a shipped skill into `<home>/skills/<slug>/SKILL.md` as an
  ## explicit fork — the step a bundled skill needs before propose can
  ## draft it. The slug rule is propose's own (one folder name, never a
  ## path), the read is byte-identical, and an existing home copy always
  ## wins: forking twice is a sentence naming the copy, never an
  ## overwrite. Nothing here compiles or installs; approve stays the
  ## only path to a plugin.
  let why = skillGraphSlugError(slug)
  if why.len > 0:
    return ForkSkillResult(error: why)
  var src = ""
  for dir in bundled:
    # Both shipped layouts: <dir>/<slug> and the community shelf
    # <dir>/community/<slug> — the listing walk finds the nested
    # form, so the fork must too or community skills cannot fork.
    for cand in [absolutePath(dir) / slug / "SKILL.md",
                 absolutePath(dir) / "community" / slug / "SKILL.md"]:
      if fileExists(cand):
        src = cand
        break
    if src.len > 0:
      break
  if src.len == 0:
    return ForkSkillResult(
      error: "no bundled skill named '" & slug & "'")
  let dest = absolutePath(home) / "skills" / slug / "SKILL.md"
  let rel = "skills" / slug / "SKILL.md"
  if fileExists(dest):
    return ForkSkillResult(
      error: "already in your skills: edit " & rel & " there")
  var text: string
  try:
    text = readFile(src)
  except IOError as exc:
    return ForkSkillResult(
      error: "cannot read the bundled skill: " & exc.msg)
  if not validSkillDoc(text):
    return ForkSkillResult(
      error: "the bundled skill is not a valid SKILL.md")
  try:
    createDir(parentDir(dest))
    writeFile(dest, text.strip() & "\n")
  except OSError as exc:
    return ForkSkillResult(error: "cannot write the fork: " & exc.msg)
  except IOError as exc:
    return ForkSkillResult(error: "cannot write the fork: " & exc.msg)
  ForkSkillResult(ok: true, path: rel)
