## Live memory — the layer that makes Waku remember between turns.
##
## Port of `waku/memory/__init__.py` (facade), `retrieval_gate.py` and
## `consolidation.py`, plus `Memory.export_markdown`. The stores
## themselves (`memory.nim`: facts/episodes CRUD over FTS5) already
## existed; what was missing was everything that USES them:
##
## - the gate: a cheap judge deciding IF a turn needs memory at all
##   (default-on retrieval is slow and biases answers);
## - gated retrieval: gate, then facts + episodes search;
## - skill matching: transparent keyword overlap, no embeddings;
## - consolidation: distill unconsolidated chats every N exchanges;
## - the MEMORY.md mirror, regenerated after every turn.
##
## `wireMemory` fills the nil-able seams (`Session.retrieve`/`skillsFor`,
## `Waku.afterTurn`) the session/app modules declared for this phase.
## Semantic backends (supabase/mem0/zep/langmem) are ported via REST and
## selected by `WAKU_SEMANTIC_STORE` (`app.nim`); sqlite stays the default
## that answers honestly everywhere else.

import std/algorithm
import std/json
import std/os
import std/re
import std/sequtils
import std/sets
import std/strutils
import std/tables
import std/times
import std/unicode

import db_connector/db_sqlite

import ./app
import ./episodes
import ./factstore
import ./graph/plugins  # pluginDir: the one filesystem question S15 asks
import ./loop
import ./session
import ./skills
import ./tools
import ./triage  # triagePromptFor: the when_to_use cards classify injects
import ./wire
import ./worker_plugin  # pluginRunHeadless: a compiled skill as a worker turn

const
  gatePrompt* = """You are a retrieval gate for a personal assistant's long-term memory.
Given the user's message, decide if answering well requires the user's stored
memories (facts about people, projects, preferences, or past events).

Reply with ONLY this JSON, nothing else:
{"retrieve": true/false, "query": "<search keywords if true, else empty>", "reason": "<5 words>"}

General knowledge, math, small talk, or self-contained requests → false.
Anything referencing the user's life, people, plans, or history → true.

User message: {message}"""
    ## Verbatim `GATE_PROMPT` (`{message}` fills like Python's
    ## `.format`; `triagePrompt` uses the same `formatTemplate` seam).

  summarizerPrompt* = """You distill a personal assistant's recent conversation into long-term memory.

From the exchanges below, extract:
1. durable facts about the user, their people, projects, or preferences —
   only things worth remembering in a month; skip chit-chat and one-offs.
2. one single-sentence episode summarizing what happened in this conversation.

Extract only what the person said. Never extract from the assistant's replies,
and never extract what the assistant's memory holds or lacks, such as "no
address is stored" or "it could not find X". An answer the assistant gave is
not a fact about the person.

Reply with ONLY this JSON:
{"facts": [{"subject": "<who/what>", "content": "<one sentence>"}], "episode": "<one sentence>"}

Exchanges:
{log}"""
    ## Verbatim `SUMMARIZER_PROMPT`.

  reportRule* = """

These exchanges saved a research report, so its findings are already kept
in the report. Do NOT extract facts about the companies, products or markets
it covers. Keep only facts about the user, their people, or a decision they
made, at most 2, and set "company_research" to false.
The report:
{report}"""
    ## Port of `REPORT_RULE` with `REPORT_TURN_MAX_FACTS` (= 2) written
    ## out, added to the prompt when the batch saved a report (spec 009 B).
  reportTurnMaxFacts* = 2

  consolidationMaxRows* = 200
    ## OCR slice 6 (MEMORY): oldest pending rows one pass may distill.
    ## The backlog used to be selected whole and prompted whole, so a
    ## summarizer that kept failing retried an ever-growing head batch
    ## until it blew the context; the cap bounds one pass (the rest
    ## stays pending for the next).
  consolidationMaxLogChars* = 32000
    ## Total exchange text one consolidation prompt may carry.
  consolidationMaxReportChars* = 16000
    ## The research report spliced into the prompt is capped too.
  # The assistant's own operating state, in a proposed fact. Each pattern is
  # narrow on purpose: "work-life balance" and "pays by credit card" are
  # about the person and are kept; "balance" counts only beside money or an
  # account.
  moneyishPattern* = "\\$|\\busd\\b|\\bcredits?\\b|\\bmicro\\b|\\baccount\\b|" &
    "\\bwallet\\b|\\btop(?:ped)?[- ]?up\\b|\\binsufficient\\b|\\btreg\\b|" &
    "\\bapi\\b"

  opsStatePattern* = "\\binsufficient\\b|" &
    "\\b(?:out of|no|remaining|left in)\\s+(?:\\w+\\s+)?credits?\\b|" &
    "\\bcredits?\\s+(?:left|remaining|balance)\\b|" &
    "\\d[\\d,.]*\\s*micro(?:-?usd)?\\b|" &
    "\\b(?:http|status(?: code)?|error(?: code)?)\\s*[45]\\d\\d\\b|" &
    "\\b(?:returned|got|hit|with|at)\\s+(?:an?\\s+)?(?:http\\s+)?(?:402|429)\\b|" &
    "\\brate[- ]limit|\\btoo many requests\\b|\\bquota (?:exceeded|hit|reached|used)\\b|" &
    "\\b\\d[\\d,.]*\\s*k?\\s*(?:input |output |prompt |completion )?tokens\\b|" &
    "\\b(?:timed out|returned an error|failed with|tool error)\\b|" &
    "\\b(?:billing|billed|charged|spend|spent)\\b.*\\b(?:treg|api|platform|waku|per call|account)\\b|" &
    "\\b(?:treg|api|platform|waku)\\b.*\\b(?:billing|billed|charged)\\b|" &
    "\\b(?:system prompt|context window|tool calls?)\\b"

  # What memory holds or lacks is the assistant's own knowledge state, the
  # same kind of sentence as a balance or an error. Each pattern needs the
  # word memory beside the storing verb, so "Sean has no passport" and
  # "Sean keeps passwords in a notes app" are about the person and stay.
  memoryStatePattern* = "\\b(?:stored|saved|recorded|kept|held|found|listed)\\s+in\\s+(?:the\\s+)?(?:waku\\s+)?memory\\b|" &
    "\\b(?:find|locate|located)\\b.*\\bin\\s+(?:the\\s+)?(?:waku\\s+)?memory\\b|" &
    "\\bno\\s+(?:record|trace|mention)\\s+of\\b.*\\bmemory\\b|" &
    "\\bmemory\\b.*\\bno\\s+(?:record|trace|mention)\\s+of\\b|" &
    "\\b(?:waku\\s+)?memory\\s+(?:has|holds|contains|lacks)\\s+(?:no|nothing)\\b"

const
  recallRule* = """
These exchanges answered from memory that is already kept, quoted below. Do NOT
extract a fact it already holds, even reworded. Keep only what is new: what
the user said, decided or asked to note.
Memory read this turn:
{recalled}"""
    ## Added to the prompt when the turn answered from memory it read. The
    ## deterministic `restatesFact` check below is what guarantees the drop;
    ## this only saves the summariser proposing what would be dropped.
  recallPromptChars* = 6000
    ## How much of the recalled memory goes into the prompt. The
    ## `restatesFact` check reads all of it.
    ## The most loose facts a report turn keeps, whatever the model
    ## proposed (port of `REPORT_TURN_MAX_FACTS`).

proc formatPrompt*(prompt, message: string): string =
  ## The one substitution both prompts need (`{message}` / `{log}`).
  prompt.replace("{message}", message).replace("{log}", message)

var lastGateFailReason = ""
  ## The last fail-open reason `shouldRetrieve` produced, so an identical
  ## consecutive failure is marked `(repeats)` instead of announced anew.
var gateDegraded = false
  ## Phase B: set once a small-model call raises `LlmRefused`. A model
  ## that refuses will refuse again, so the gate stops calling it for
  ## the rest of the process and retrieves without gating.
var gateDegradedMsg = ""
  ## The refusal message kept for the degraded notice.

proc resetGateFailState*() =
  ## Test seam: clears the fail-open memory (last reason + degradation)
  ## so pins stay order-independent inside one test binary.
  lastGateFailReason = ""
  gateDegraded = false
  gateDegradedMsg = ""

proc gateFailNote*(base: string): string =
  ## Marks an identical consecutive fail-open reason `(repeats)` instead of
  ## announcing it anew; a different reason announces in full. A clean
  ## decision clears the memory, so the next failure is never a repeat.
  if base == lastGateFailReason:
    return base & " (repeats)"
  lastGateFailReason = base
  result = base

proc shouldRetrieve*(client: LlmClient, smallModel,
    message: string): tuple[retrieve: bool, query, reason: string] =
  ## `(retrieve?, search_query, reason)`, failing open: a gate error — or
  ## a reply with no JSON — retrieves with the raw message, because a
  ## stale memory beats a lost one. The `{...}` slice mirrors Python's
  ## `text.index("{")` → `text.rindex("}")`.
  if gateDegraded:
    # Phase B: the small model refused before; never call it again in
    # this process. Retrieve without gating; the notice stays identical.
    return (true, message, "gate failed open: " & gateDegradedMsg &
      " (repeats) (gate degraded)")
  try:
    let req = %*{"model": smallModel, "max_tokens": 600,
                 "messages": @[%*{"role": "user",
                   "content": formatPrompt(gatePrompt, message)}]}
    let text = textOf(client.create(req).jget("content"))
    let a = text.find('{')
    if a < 0:
      return (true, message,
        gateFailNote("gate returned no JSON — failing open"))
    let b = text.rfind('}')
    if b < a:
      return (true, message,
        gateFailNote("gate returned no JSON — failing open"))
    let decision = parseJson(text[a .. b])
    lastGateFailReason = ""
    return (decision.jget("retrieve").getBool(true),
            decision.jget("query").getStr(message),
            decision.jget("reason").getStr(""))
  except LlmRefused as exc:
    gateDegraded = true
    gateDegradedMsg = errorText(exc)
    let base = "gate failed open: " & gateDegradedMsg
    return (true, message, gateFailNote(base))
  except CatchableError as exc:
    let base = "gate failed open: " & errorText(exc)
    return (true, message, gateFailNote(base))

proc retrieveByQuery*(db: DbConn, facts: FactStore, episodes: EpisodeStore,
    query: string, topK: int): string =
  ## Facts plus 3 episodes for one query, both through their contracts:
  ## the episodic side grew its own backend (Obsidian), so sqlite-direct
  ## reads here would silently ignore the vault. The search half of
  ## `gatedRetrieve`, split out so a decision-resolved retrieve (S18)
  ## searches the raw message without re-judging.
  var found = facts.search(query, topK)
  for e in episodes.search(query, 3):
    found.add(e)
  found.join("\n")

proc gatedRetrieve*(db: DbConn, facts: FactStore, episodes: EpisodeStore,
    client: LlmClient,
    smallModel: string, topK: int, message: string,
    notify: Observer = nil): string =
  ## Port of `Memory.gated_retrieve`: the gate decides (and is announced
  ## on `notify`, like Python), then facts plus 3 episodes join with
  ## newlines. "" means "nothing relevant" — or a skip. The gate's
  ## own call is metered, so its dollars reach the ledger like the loop's.
  let (retrieve, query, reason) = shouldRetrieve(
    meteredClient(client, "gate", smallModel, notify), smallModel,
    message)
  if not notify.isNil:
    notify("gate", %*{"decision": (if retrieve: "retrieve" else: "skip"),
                       "reason": reason})
  if not retrieve:
    return ""
  retrieveByQuery(db, facts, episodes, query, topK)

proc decisionPrompt*(message: string, offeredRoutes: seq[string],
                     home: string, bundled: seq[string]): string =
  ## The S18 decision prompt (T19 standalone): one classifier
  ## instruction whose ONLY output shape is the decision schema.
  ## It does not reuse triagePromptFor wholesale: that prompt's own
  ## classify JSON format rode along and won in live decision
  ## samples, leaving every decision field unresolved. Route
  ## guidance quotes the same quick/full wording and the same
  ## agent legend triage injects (routeLegendFor).
  var skillsText = ""
  for info in listDistribSkills(home, bundled):
    var desc = ""
    try:
      desc = frontmatterValue(frontmatterOf(readFile(info.path)),
        "description")
    except IOError:
      desc = ""
    skillsText.add("- " & info.name & ": " & desc & "\n")
  var routesText = "- quick: greetings, thanks, acknowledgements, pure small talk: nothing to do, nothing to look up.\n" &
    "- full: anything mentioning tasks, schedules, people, notes, memory, identity, or personal preferences, and any chat that needs a tool or a memory to answer. When unsure, choose full.\n"
  let legend = routeLegendFor(offeredRoutes)
  if legend.len > 0:
    routesText.add(legend.strip(leading = true, trailing = false) & "\n")
  result = "You are Waku's turn classifier. Reply with ONLY one JSON object, no prose before or after it:\n" &
    "{\"route\": \"<one route label below>\", \"skill\": \"<one skill name below, or null>\", \"retrieve\": true/false}\n\n" &
    "Routes:\n" & routesText &
    "\nSkills (name: description):\n" &
    (if skillsText.len > 0: skillsText else: "(none)\n") &
    "\nUser message: " & message &
    "\n\nReply with ONLY the JSON object now."


const decisionMaxTokens* = 1200
  ## T19: the decision call is mechanical classification with
  ## reasoning OFF (cf. the S15 router precedent) and this raised
  ## cap: at 600 shared with reasoning, live samples produced no
  ## parseable decision (2/2 falsification samples, L34/L35).


proc decideTurn*(client: LlmClient, smallModel, message: string,
                 offeredRoutes: seq[string], home: string,
                 bundled: seq[string],
                 notify: Observer = nil): TurnDecision =
  ## One small-model call for the whole turn (S18), metered as kind
  ## "decision" like the gate's and triage's side calls. The reply is
  ## sliced `{...}` and parsed defensively exactly like the gate's;
  ## anything unparseable, a raising client, or a non-object yields
  ## the all-fallback decision (`hasDecision` false). Each field then
  ## resolves on its own: route must be an offered label, skill must
  ## be null (resolved-none) or a distributable skill name, retrieve
  ## must be a bool — anything else leaves that field unresolved and
  ## its consumer falls back to today's own call or scorer.
  var skillNames: seq[string] = @[]
  for info in listDistribSkills(home, bundled):
    skillNames.add(info.name)
  if smallModel.len == 0:
    return result  # no small model wired: no call, every field falls back
  try:
    let req = %*{"model": smallModel, "max_tokens": decisionMaxTokens,
                 "reasoning": {"enabled": false},
                 "messages": @[%*{"role": "user",
                   "content": decisionPrompt(message, offeredRoutes,
                     home, bundled)}]}
    let text = textOf(meteredClient(client, "decision", smallModel,
      notify).create(req).jget("content"))
    let a = text.find('{')
    if a < 0:
      return result
    let b = text.rfind('}')
    if b < a:
      return result
    let obj = parseJson(text[a .. b])
    if obj.kind != JObject:
      return result
    result.hasDecision = true
    let routeNode = obj.jget("route")
    if routeNode.kind == JString and routeNode.getStr() in offeredRoutes:
      result.routeResolved = true
      result.route = routeNode.getStr()
    # `jget` reads a missing skill as JNull too, so the hasKey check is
    # what tells an explicit null (decided-none) from a field that
    # never arrived (fallback).
    let skillNode = obj.jget("skill")
    if obj.hasKey("skill") and skillNode.kind == JNull:
      result.skillResolved = true
    elif skillNode.kind == JString and skillNode.getStr() in skillNames:
      result.skillResolved = true
      result.skill = skillNode.getStr()
    let retrieveNode = obj.jget("retrieve")
    if retrieveNode.kind == JBool:
      result.retrieveResolved = true
      result.retrieve = retrieveNode.getBool()
  except CatchableError:
    discard  # fail open: every field falls back to today's behaviour

proc skillWords(text: string): seq[string] =
  ## Lowercase `[a-z0-9]{3,}` runs, like Python's
  ## `re.findall(r"[a-z0-9]{3,}", message.lower())` (unicode-lowered
  ## first, so `ß` behaves the same there as here).
  var cur = ""
  for r in text.toLower().runes:
    if r.ord < 128:
      let c = chr(r.ord)
      if c in {'a' .. 'z', '0' .. '9'}:
        cur.add(c)
        continue
    if cur.len >= 3:
      result.add(cur)
    cur = ""
  if cur.len >= 3:
    result.add(cur)

const skillPromptMax* = 2
  ## How many matched skills may reach the prompt — and therefore how many
  ## the installed-plugin search considers. One number for both sides of
  ## S15, so "a matched skill" can never mean two different lists.

proc skillBodyOf*(text: string): string =
  ## The body under the frontmatter: the lines after the second
  ## `---` line, joined and stripped. No closed frontmatter, no
  ## body — `""`, the behaviour the scorer has always had. Exported
  ## so distillation (S11) hashes and sections exactly the text the
  ## S8 stamps were minted over.
  let lines = text.splitLines()
  var bars = 0
  var k = 0
  for i, line in lines:
    if line.strip() == "---":
      inc bars
      if bars == 2:
        k = i + 1
        break
  if bars == 2:
    result = lines[k .. ^1].join("\n").strip()

proc scoredSkills*(home: string, bundled: seq[string],
    message: string): seq[(int, string, string)] =
  ## (overlap, name, body), best first: the shared scorer behind
  ## `matchingSkills` and the research detector, so both read the same
  ## match and cannot drift from each other.
  let msgWords = skillWords(message)
  result = @[]
  for info in listDistribSkills(home, bundled):
    var text = ""
    try:
      text = readFile(info.path)
    except IOError:
      continue
    let desc = frontmatterValue(frontmatterOf(text), "description")
    let skillSet = skillWords(info.name & " " & desc)
    var overlap = 0
    for w in msgWords:
      if w in skillSet:
        inc overlap
    if overlap >= 2:
      result.add((overlap, info.name, skillBodyOf(text)))
  result.sort(proc(a, b: (int, string, string)): int = cmp(b[0], a[0]))

proc matchingSkillNames*(home: string, bundled: seq[string],
    message: string): seq[string] =
  ## Every matched skill name, best first, uncapped: the research detector
  ## asks whether the skill fired at all, not whether it made the top two.
  for (_, name, _) in scoredSkills(home, bundled, message):
    result.add(name)

proc matchingSkills*(home: string, bundled: seq[string],
    message: string, maxSkills = skillPromptMax): string =
  ## Port of `Memory.matching_skills`: `### name\\nbody` per skill whose
  ## name+description share 2+ keywords with the message (best first).
  ## `listDistribSkills` reads disk on every call, so an added skill is
  ## live next turn — Python's rescan-on-change, without the cache.
  var chunks: seq[string] = @[]
  let scored = scoredSkills(home, bundled, message)
  for i in 0 ..< min(maxSkills, scored.len):
    chunks.add("### " & scored[i][1] & "\n" & scored[i][2])
  return chunks.join("\n\n")

proc fnv1a64Hex*(text: string): string =
  ## FNV-1a 64 as 16 hex digits — the same algorithm as the skill
  ## compile cache key (`skillcache.nim`), duplicated here because
  ## that module is downstream of this one. A body fingerprint for
  ## attribution stamps (S8), identity only, never a security bound.
  const offsetBasis = 0xcbf29ce484222325'u64
  const prime = 0x100000001b3'u64
  var h = offsetBasis
  for c in text:
    h = h xor uint64(uint8(c))
    h = h * prime
  result = h.toHex(16)

proc skillNamed(home: string, bundled: seq[string],
                name: string): tuple[found: bool, body: string] =
  ## One distributable skill's body by exact name (S18): the chosen
  ## skill's prompt chunk and stamp read the same file the scorer
  ## reads, so a decision-chosen body is byte-identical to a scored
  ## one. `found` false when no distributable skill carries the name
  ## (or its file cannot be read).
  for info in listDistribSkills(home, bundled):
    if info.name == name:
      try:
        return (true, skillBodyOf(readFile(info.path)))
      except IOError:
        return (false, "")
  (false, "")

proc matchedSkillStamps*(home: string, bundled: seq[string],
                         message: string): seq[string] =
  ## S8 attribution stamps: `"name@bodyhash"` for the skills this
  ## message actually loads into the prompt (the top-`skillPromptMax`,
  ## same scorer as `matchingSkills`), best first. The hash pins the
  ## exact body the turn saw, so a later distillation can tell which
  ## SKILL.md version an execution demonstrated — recomputing matches
  ## read-side (what observability does today) cannot.
  let scored = scoredSkills(home, bundled, message)
  for i in 0 ..< min(skillPromptMax, scored.len):
    result.add(scored[i][1] & "@" & fnv1a64Hex(scored[i][2]))

type
  SkillWorkerRun* = proc(home, skill, message, memText, model: string,
                         client: LlmClient): JsonNode {.closure.}
    ## How one installed skill is executed (S15). `headlessSkillRun` is
    ## the real answer — `pluginRunHeadless`, the same entry point
    ## `waku --role worker --agent plugin:<name>` uses — and tests inject
    ## a recording so the decision around it can be pinned without a `.so`.

proc installedSkill*(home, name: string): bool =
  ## The whole installation signal (S15): the file exists. Nothing here
  ## compiles and nothing inspects a manifest — the loop uses what is
  ## installed, and compiling is only ever the dashboard's explicit
  ## action (S14).
  ##
  ## S15d, the namespace caveat: `<home>/plugins` is loaded IN-PROCESS at
  ## startup (`loadPluginGraphs` in `waku.nim`), so an installed skill also
  ## becomes the graph node `plugin:<name>`. A skill whose name collides
  ## with an existing plugin shares that namespace, and the process may
  ## already hold a library under that name for its whole lifetime: this
  ## file is not necessarily the loop's own, and the loop must not assume
  ## it is.
  fileExists(pluginDir(home) / name & ".so")

proc headlessSkillRun(settings: Settings = Settings(),
    mcpTools: seq[Tool] = @[]): SkillWorkerRun =
  ## The production runner: the skill's compiled graph, headless, through
  ## the one worker entry point the delegation path already uses.
  ## S16/S19: the caller threads its real settings and the MCP
  ## list (presence plus the filtered callable search tool,
  ## wireMemory snapshots both, dashboard-style) so a
  ## self_inventory node here names the same store and brain state
  ## the rehearsal and the worker subprocess name; the defaults
  ## stay the safe gates for callers that loaded neither.
  result = proc(home, skill, message, memText, model: string,
                client: LlmClient): JsonNode {.closure.} =
    pluginRunHeadless(home, skill, message, model, memText, client,
      gmailEnabled = settings.gmail, settings = settings,
      mcpTools = mcpTools, ghEnabled = settings.ghTool,
      ghRepo = settings.ghRepo)

proc runChosenSkill(home, chosen, message, memText, model: string,
                    client: LlmClient, run: SkillWorkerRun,
                    notify: Observer): SkillTurn =
  ## The run half of `skillWorkerTurn`, shared by the scorer path and
  ## the S18 decision path: execute `chosen` (already known installed)
  ## headless and decline honestly on every failure, exactly as the
  ## scorer path always has (S15b: book the spend, then fall back).
  let worker = if run.isNil: headlessSkillRun() else: run
  var turn: SkillTurn = (answered: false, skill: chosen, reply: "",
                         reason: "")
  ## S16 + S23: the run's own token counts. `pluginRunHeadless` answers them in
  ## `usage`. S23: a run that spent tokens then raised or answered nothing
  ## still books what it spent — only ineligible manifests and runs that
  ## reported no llm call book nothing (`worker_plugin`'s no-invented-charge rule).
  var usage = newJNull()
  try:
    let answer = worker(home, chosen, message, memText, model, client)
    if not answer.isNil and answer.kind == JObject:
      turn.reply = answer.jget("reply").getStr()
      usage = answer.jget("usage")
    if turn.reply.strip().len == 0:
      turn.reason = "the skill answered nothing"
      turn.reply = ""
    else:
      turn.answered = true
  except PluginFailed as pf:
    turn.reason = "the plugin failed: " & errorText(pf)
    if not pf.usage.isNil and pf.usage.kind == JObject:
      usage = pf.usage
  except CatchableError as exc:
    turn.reason = "the plugin failed: " & errorText(exc)
  if not notify.isNil:
    notify("skill", %*{"skill": chosen,
                       "mode": (if turn.answered: "worker" else: "text"),
                       "reason": turn.reason})
    # S16: the skill's tokens reach the SAME ledger as the loop, through
    # the flat `cost` event the delegated worker path already emits (the
    # tracer's `cost` branch books it and stamps `cost_usd`). `kind` names
    # the skill, so `usage.jsonl` says which compiled skill spent the
    # tokens. Emitted HERE, beside the `skill` line, because the tracer is
    # turn-scoped: `endTurn` blanks the turn id, so a row written after
    # the turn closes would carry no `turn_id`.
    if usage.kind == JObject:
      notify("cost", %*{"kind": "skill:" & chosen,
                        "model": usage.jget("model").getStr(model),
                        "in": usage.jget("in").getInt(0),
                        "out": usage.jget("out").getInt(0)})
  result = turn

proc skillWorkerTurn*(home: string, bundled: seq[string], message, memText,
    model: string, client: LlmClient, run: SkillWorkerRun = nil,
    notify: Observer = nil): SkillTurn =
  ## S15/S15b: the first MATCHED skill that has an installed plugin answers
  ## the turn; every other outcome answers `answered=false` with a reason
  ## and leaves today's text path to answer it.
  ##
  ## The list is `scoredSkills`, capped exactly like `matchingSkills`, so
  ## "matched" means one thing on both sides. The search takes the first
  ## *installed* skill rather than only the top match, so a compiled skill
  ## still runs when a better text match exists — and the line this emits
  ## names which skill answered, so that choice is never a guess.
  ##
  ## Nothing escapes: a load failure, an ineligible manifest, an empty
  ## reply and any raise all become a reason. S15b forbids a compiled
  ## skill from failing a turn the text path would have answered, so this
  ## proc declines instead of raising.
  let scored = scoredSkills(home, bundled, message)
  var chosen = ""
  for i in 0 ..< min(skillPromptMax, scored.len):
    if installedSkill(home, scored[i][1]):
      chosen = scored[i][1]
      break
  if chosen.len == 0:
    return  # nothing installed: today's path, and not one word about it
  runChosenSkill(home, chosen, message, memText, model, client, run, notify)

proc skillWorkerTurnFor*(home, skill, message, memText, model: string,
    client: LlmClient, run: SkillWorkerRun = nil,
    notify: Observer = nil): SkillTurn =
  ## S18: the decision path — `skill` is the decision's chosen skill,
  ## taken as-is (no scorer). It answers iff installed, through the
  ## same `runChosenSkill` core the scorer path uses; an empty skill
  ## (decided-none) or one with nothing installed declines in silence,
  ## exactly like the scorer path's nothing-installed case.
  if skill.len == 0 or not installedSkill(home, skill):
    return
  runChosenSkill(home, skill, message, memText, model, client, run, notify)

proc opsState*(fact: JsonNode): bool =
  ## True when a proposed fact is about the assistant's own
  ## operating state (a balance, credits, billing, a 402 or
  ## 429, a rate limit, a tool error, a token count, how the
  ## harness works) rather than about the user. Such a fact
  ## is stale within the hour, so it is never kept. Port of
  ## `is_ops_state`: `balance` counts only beside money or an
  ## account, so "work-life balance" and "pays by credit
  ## card" stay facts about the person.
  let text = fact.jget("subject").getStr() & " " &
    fact.jget("content").getStr()
  if text.findAll(re("\\bbalance\\b", flags = {reIgnoreCase})).len > 0 and
      text.findAll(re(moneyishPattern, flags = {reIgnoreCase})).len > 0:
    return true
  text.findAll(re(opsStatePattern, flags = {reIgnoreCase})).len > 0

proc memoryState*(fact: JsonNode): bool =
  ## True when a proposed fact only describes what memory
  ## holds or lacks, such as "no address is stored in memory".
  ## The assistant said it, not the person, and it is stale
  ## as soon as the thing is saved. Port of `is_memory_state`:
  ## each pattern needs the word memory beside the storing
  ## verb, so "Sean has no passport" and "Sean keeps
  ## passwords in a notes app" are about the person and stay.
  let text = fact.jget("subject").getStr() & " " &
    fact.jget("content").getStr()
  text.findAll(re(memoryStatePattern, flags = {reIgnoreCase})).len > 0

proc aboutReport*(fact: JsonNode, report: string): bool =
  ## A fact whose subject the report names is a finding, and the report
  ## already holds it: "Mem0" in a report on mem0's competitors. Port of
  ## `_about_report` (whole-word, case-insensitive; a subject shorter than
  ## two characters never matches).
  let subject = strutils.splitWhitespace(
    fact.jget("subject").getStr()).join(" ")
  if subject.len < 2:
    return false
  var rx = "(?<!\\w)"
  for r in subject.runes:
    let c = chr(r.ord)
    if c in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}:
      rx.add(c)
    else:
      rx.add("\\" & c)
  rx.add("(?!\\w)")
  try:
    let found = report.replace("\n", " ").findAll(
      re(rx, flags = {reIgnoreCase}))
    return found.len > 0
  except RegexError:
    false

proc recallWords*(text: string): HashSet[string] =
  ## The words of a text, lowercased, as `restatesFact` compares them:
  ## `"$10M,"` is `"10m"`, `"Mem0's"` is `"mem0"`, and a date like
  ## `2026-10-05` stays one word, so it never matches a bare `2026`. Port of
  ## `_words` (escaped line breaks and apostrophes read as the characters
  ## they are — a tool's answer is often JSON).
  ##
  ## Case runs on ASCII (`isUpperAscii`): a non-ASCII capital is not a name
  ## here, while Python counts it. The suite is ASCII; the divergence only
  ## matters for words like `"Ünter"`, which keep their fact instead of
  ## dropping it — the safe direction.
  let readable = text.replace("\\n", " ").replace("\\r", " ")
    .replace("\\t", " ").replace("\\u2019", "'").replace("\u2019", "'")
  result = initHashSet[string]()
  for word in readable.findAll(re"[\w$'.,%-]+"):
    var w = word.strip(leading = true, trailing = true, chars = {'\'', '.', ',', '-'})
    w = w.strip(leading = true, trailing = false, chars = {'$'}).toLowerAscii()
    if w.endsWith("'s"):
      w = w[0 .. ^3]
    if w.len > 0:
      result.incl(w)

proc restatesFact*(content, recalled: string): bool =
  ## True when the fact only repeats memory the turn read: it has a number
  ## or a date, and every name, number and date in it (each word with a
  ## capital letter or a digit) is already in `recalled`. Port of `restates`.
  ##
  ## `"Zep raised a $2.3M pre-seed round on 2023-12-27."` restates a report
  ## that holds Zep, $2.3M and 2023-12-27. `"Zep raised again in 2026"`
  ## does not: 2026 is new. A fact with no number is never dropped here,
  ## however familiar its names — something new the user says is never lost;
  ## RECALL_RULE asks the summariser to leave those out instead.
  let clean = content.replace("\u2019", "'")
  # Normalized FIRST, like Python's `_words(" ".join(...))`: the number
  # test reads `"10m"`, not `"$10M"` — checking raw tokens would miss a
  # fact whose only number wears a `$`.
  var key = initHashSet[string]()
  for w in strutils.splitWhitespace(clean):
    var signal = false
    for ch in w:
      if ch.isUpperAscii or ch.isDigit:
        signal = true
        break
    if signal:
      for part in recallWords(w):
        key.incl(part)
  var hasNumber = false
  for w in key:
    if w.len > 0 and w[0].isDigit:
      hasNumber = true
      break
  if not hasNumber:
    return false
  let known = recallWords(recalled)
  for w in key:
    if w notin known:
      return false
  true

proc consolidationPrompt*(log, reportBody, recalled: string): string =
  ## The summarizer prompt: log, plus the report rule, plus the recall rule
  ## (capped). Extracted so tests pin the rules without spending a model
  ## call — the prompt only SAVES proposals, the `restatesFact` filter is
  ## what guarantees the drop.
  result = formatPrompt(summarizerPrompt, log)
  if reportBody.len > 0:
    result = result & reportRule.replace("{report}",
      reportBody[0 ..< min(reportBody.len, consolidationMaxReportChars)])
  if recalled.len > 0:
    result = result & recallRule.replace("{recalled}",
      recalled[0 ..< min(recalled.len, recallPromptChars)])

proc consolidateIfDue*(db: DbConn, facts: FactStore, episodes: EpisodeStore,
    client: LlmClient,
    smallModel: string, everyN: int, notify: Observer = nil,
    reportBody: string = "", recalled: string = ""): int =
  ## Port of `consolidate_if_due`: fewer than `everyN` exchanges (2 rows
  ## each) pending means not due. A distilled fact needs subject AND
  ## content; the log rows flip to consolidated only after the writes —
  ## a failure anywhere keeps them pending for next time, never loses
  ## them. Returns new facts written. `reportBody` is the research report
  ## this turn saved (spec 009 B): the prompt then caps the batch at two
  ## facts about the person and drops what the report already holds.
  ## `recalled` is the memory this turn read (the gate's text, retained by
  ## the wiring): a proposed fact that only restates it is dropped, and the
  ## prompt carries the rule. Empty disables both — the old behavior.
  let rowLimit = max(consolidationMaxRows, everyN * 2)
  var rows: seq[Row] = @[]
  for row in db.getAllRows(sql(
      "SELECT id, role, content FROM chat_log WHERE consolidated = 0 " &
      "ORDER BY id LIMIT ?"), $rowLimit):
    rows.add(row)
  if rows.len < everyN * 2:
    return 0
  # Bound the batch by total prompt size as well as rows (OCR slice
  # 6): only the rows that ENTER the prompt retire below, so rows
  # past the budget stay pending instead of being marked unseen.
  var log: seq[string] = @[]
  var batch: seq[Row] = @[]
  var logChars = 0
  for r in rows:
    let line = r[1] & ": " & r[2]
    if batch.len >= everyN * 2 and
        logChars + line.len > consolidationMaxLogChars:
      break
    batch.add(r)
    log.add(line)
    logChars += line.len
  rows = batch
  var distilled: JsonNode
  let prompt = consolidationPrompt(log.join("\n"), reportBody, recalled)
  try:
    let req = %*{"model": smallModel, "max_tokens": 4096,
                 "messages": @[%*{"role": "user",
                   "content": prompt}]}
    let text = textOf(meteredClient(client, "consolidation",
      smallModel, notify).create(req).jget("content"))
    let braceOpen = text.find('{')
    let braceClose = text.rfind('}')
    if braceOpen < 0 or braceClose < braceOpen:
      return 0
    distilled = parseJson(text[braceOpen .. braceClose])
  except CatchableError:
    return 0
  var count = 0
  var kept: seq[JsonNode] = @[]
  if distilled.kind == JObject:
    let items = distilled.jget("facts")
    if items.kind == JArray:
      # Spec 009 B: with a report in the batch, facts about what the report
      # covers are dropped (the report holds them) and at most two about
      # the person survive.
      for fact in items:
        kept.add(fact)
      # The assistant's own operating state — a balance, a 402,
      # a token count, what memory holds or lacks — is never a
      # fact about the person: stale within the hour, whatever
      # the summariser proposed. Dropped before the report rule,
      # like Python's `kept_if_due`.
      var durable: seq[JsonNode] = @[]
      for fact in kept:
        if not opsState(fact) and not memoryState(fact):
          durable.add(fact)
      kept = durable
      if reportBody.len > 0:
        var aboutPerson: seq[JsonNode] = @[]
        for fact in kept:
          if not aboutReport(fact, reportBody):
            aboutPerson.add(fact)
        kept = @[]
        for i, fact in aboutPerson:
          if i >= reportTurnMaxFacts:
            break
          kept.add(fact)
      # A recall turn must not keep what it read: a proposed fact whose
      # every name, number and date is already in `recalled` is dropped.
      # Empty recalled disables the rule — this proc then behaves exactly
      # as before, which is what every older pin asserts.
      if recalled.len > 0:
        var fresh: seq[JsonNode] = @[]
        for fact in kept:
          if not restatesFact(fact.jget("content").getStr(), recalled):
            fresh.add(fact)
        kept = fresh
  # OCR slice 6 (MEMORY): the whole write-back — facts, episode and
  # the consolidated marks — is ONE transaction on this connection.
  # Same-connection stores (the sqlite default) participate, so a
  # failure midway (an episode add raising after facts landed) rolls
  # everything back and the rows stay pending: the retry re-distills
  # instead of duplicating facts over unmarked rows. Remote stores
  # cannot roll back inside this transaction; their adds happen
  # before the marks either way, so a remote failure still leaves
  # the rows pending for the retry.
  db.exec(sql"BEGIN IMMEDIATE")
  try:
    if distilled.kind == JObject:
      let items = distilled.jget("facts")
      if items.kind == JArray:
        for fact in kept:
          let subject = fact.jget("subject").getStr()
          let content = fact.jget("content").getStr()
          if subject.len > 0 and content.len > 0:
            facts.add(subject, content, "consolidation")
            inc count
      let episode = distilled.jget("episode").getStr()
      if episode.len > 0:
        episodes.add(episode, format(now(), "yyyy-MM-dd"))
    var ids: seq[string] = @[]
    for r in rows:
      ids.add(r[0])
    var holders: seq[string] = @[]
    for _ in ids:
      holders.add("?")
    db.exec(sql("UPDATE chat_log SET consolidated = 1 WHERE id IN (" &
      holders.join(",") & ")"), ids)
    db.exec(sql"COMMIT")
  except CatchableError:
    try:
      db.exec(sql"ROLLBACK")
    except CatchableError:
      discard
    raise
  return count

proc exportMarkdown*(db: DbConn, home: string) =
  ## Port of `Memory.export_markdown`: the human-readable mirror next to
  ## `state.db`. Generated view, refreshed after every turn — the tables
  ## stay the source of truth.
  var facts: seq[string] = @[]
  for row in db.getAllRows(sql(
      "SELECT subject, content FROM facts ORDER BY subject, id")):
    facts.add("- **" & row[0] & "** — " & row[1])
  var eps: seq[string] = @[]
  for row in db.getAllRows(sql(
      "SELECT happened_at, summary FROM episodes ORDER BY happened_at " &
      "DESC, id DESC")):
    eps.add("- **" & row[0] & "** — " & row[1])
  let text = "# Waku memory\n\n" &
    "_A human-readable mirror of what Waku remembers. The source of truth is " &
    "`state.db` (the `facts` and `episodes` tables, keyword-searchable via " &
    "FTS5); this file is regenerated after every turn._\n\n" &
    "## Facts — semantic memory (" & $facts.len & ")\n\n" &
    (if facts.len > 0: facts.join("\n") else: "_none yet_") & "\n\n" &
    "## Episodes — episodic memory (" & $eps.len & ")\n\n" &
    (if eps.len > 0: eps.join("\n") else: "_none yet_") & "\n"
  writeFile(home / "MEMORY.md", text)

type
  DecisionCache = ref object
    ## The per-turn decision cell (S18): one computation per wired
    ## turn, shared by every seam closure below. Keyed by (turn,
    ## message) — OCR slice 6: message alone let two interleaved
    ## turns with the same text share one decision. Cleared by
    ## `respond` (through `decisionReset`) and by a successful
    ## `afterTurn`.
    turnKey: string
    message: string
    computed: bool
    decision: TurnDecision

proc wireMemory*(w: var Waku, settings: Settings, db: DbConn,
    client: LlmClient, bundled: seq[string]) =
  ## Fill the seams the session/app modules declared for this phase:
  ## gated retrieval + skill matching behind the prompt, an installed
  ## compiled skill as the turn's answer (S15), consolidation +
  ## MEMORY.md sync behind `afterTurn`, and the S18 per-turn decision
  ## every seam consults first (one small-model call per wired turn).
  ## Builders (CLI, dashboard,
  ## gateways) call this once per agent; tests keep building unwired
  ## agents straight from `newWaku`.
  let cell = w.reportCell   ## the turn's saved report, read through a ref
  let saved = w.savedCell   ## ditto: the facts save_note saved
  let facts = w.facts       ## ditto: a `var Waku` cannot be captured
  let episodes = w.episodes ## the episodic twin of the line above
  let tracer = w.tracer     ## a ref: the current turn id is readable
  ## What the gate found this turn, kept for consolidation: a recall turn
  ## must not keep what it read. OCR slice 6 (MEMORY): keyed BY TURN,
  ## not one shared cell — the seams carry no turn id, so the key is
  ## the tracer's current turn (`respond` mints it per turn), falling
  ## back to the message for direct seam calls outside a turn.
  ## Interleaved turns (turn A retrieves, turn B retrieves, turn A
  ## continues) can no longer read each other's recalled memory.
  var recalledByTurn = initTable[string, string]()
  var lastTurnKey = ""
  let turnKeyFor = proc(message: string): string {.closure.} =
    result = if not tracer.isNil and tracer.turnId.len > 0:
               tracer.turnId
             else:
               "msg:" & message
    lastTurnKey = result
  let currentTurnKey = proc(): string {.closure.} =
    if not tracer.isNil and tracer.turnId.len > 0:
      tracer.turnId
    else:
      lastTurnKey
  ## The per-turn decision (S18): computed once, on the first seam
  ## consult of a turn, then shared by retrieve/skillsFor/stamps/
  ## skillTurn/researchNames and the triage binder — the seams used
  ## to recompute independently 3-4 times a turn. The routes cell
  ## starts at quick/full; `bindTriageTurn` refreshes it from the
  ## live roster, and a decision for another route simply does not
  ## resolve for the graph that cannot receive it.
  let routesCell = DecisionRoutesCell(routes: @["quick", "full"])
  let decisionCache = DecisionCache()
  let home = settings.home
  let smallModel = settings.smallModel
  let model = settings.model
  let topK = settings.retrievalTopK
  let everyN = settings.consolidateEvery
  let skillRun = headlessSkillRun(settings,
    w.tools.tools.filterIt(it.name == "engram_mem_search"))
  let decideFor: DecisionFn =
    proc(message: string, notify: Observer): TurnDecision {.closure.} =
      let key = turnKeyFor(message)
      # A `msg:`-keyed entry was computed before the tracer minted
      # this turn's id (`respond` decides, then opens the trace):
      # it belongs to this turn — `decisionReset` cleared any older
      # entry at turn start — so it hits and migrates to the real
      # key instead of spending a second decision call.
      if decisionCache.computed and decisionCache.message == message and
          (decisionCache.turnKey == key or
           decisionCache.turnKey.startsWith("msg:")):
        decisionCache.turnKey = key
        return decisionCache.decision
      let offered = if routesCell.routes.len > 0: routesCell.routes
                    else: @["quick", "full"]
      var d = decideTurn(client, smallModel, message, offered, home,
        bundled, notify)
      if not d.skillResolved:
        # The recorded skill is the turn's resolved outcome: the
        # deterministic scorer's top match (its full top-2 still
        # drives the prompt on this fallback path below).
        let scored = scoredSkills(home, bundled, message)
        d.fallbackSkill = if scored.len > 0: scored[0][1] else: ""
      decisionCache.turnKey = key
      decisionCache.message = message
      decisionCache.decision = d
      decisionCache.computed = true
      d
  w.session.decisionFor = decideFor
  w.session.decisionRoutesCell = routesCell
  w.session.decisionReset =
    proc() {.closure.} =
      decisionCache.computed = false
      decisionCache.turnKey = ""
      decisionCache.message = ""
      decisionCache.decision = TurnDecision()
  w.session.retrieve =
    proc(userMessage: string, notify: Observer): string {.closure.} =
      # S18: a resolved retrieve searches (or skips) on the decision
      # alone — no gate judge call. The search query is the raw
      # message: the decision carries no query field, unlike the
      # gate's own answer on the fallback path below.
      let d = decideFor(userMessage, notify)
      let key = turnKeyFor(userMessage)
      if d.retrieveResolved:
        if not notify.isNil:
          notify("gate", %*{"decision": (if d.retrieve: "retrieve"
                                             else: "skip"),
                            "reason": "decision"})
        if not d.retrieve:
          recalledByTurn.del(key)
          return ""
        let found = retrieveByQuery(db, facts, episodes, userMessage, topK)
        recalledByTurn[key] = found
        return found
      let found = gatedRetrieve(db, facts, episodes, client, smallModel, topK,
        userMessage, notify)
      recalledByTurn[key] = found
      found
  w.session.skillsFor =
    proc(userMessage: string, notify: Observer): string {.closure.} =
      # S18: a resolved skill loads its body only (null: none, as a
      # no-match today); an unresolved one keeps the scorer's top-2.
      let d = decideFor(userMessage, notify)
      if d.skillResolved:
        if d.skill.len == 0:
          return ""
        let named = skillNamed(home, bundled, d.skill)
        if named.found:
          return "### " & d.skill & "\n" & named.body
        return ""
      matchingSkills(home, bundled, userMessage)
  w.session.skillStamps =
    proc(message: string): seq[string] {.closure.} =
      # S18: stamps derive from the decision when it resolved
      # (chosen: [name@bodyhash], null: []), keeping S8's format so
      # distillation harvest is untouched; otherwise today's top-2.
      let d = decideFor(message, nil)
      if d.skillResolved:
        if d.skill.len == 0:
          return @[]
        let named = skillNamed(home, bundled, d.skill)
        if named.found:
          return @[d.skill & "@" & fnv1a64Hex(named.body)]
        return @[]
      matchedSkillStamps(home, bundled, message)
  w.session.skillTurn =
    proc(userMessage: string, notify: Observer): SkillTurn {.closure.} =
      # S15: a matched skill with an installed plugin answers the turn
      # instead of the loop. This turn's recalled memory — the gate's
      # answer, filled by `buildSystem` a moment before the turn asks
      # — rides in as `mem_text`, the only memory channel a compiled
      # skill has (a worker runs no system prompt). Keyed by turn
      # (OCR slice 6), so another interleaved turn's memory cannot
      # ride into this turn's worker.
      # S18: a resolved skill routes straight to that skill iff
      # installed (null declines silently); unresolved keeps S15.
      let d = decideFor(userMessage, notify)
      let recalledHere = recalledByTurn.getOrDefault(
        turnKeyFor(userMessage), "")
      if d.skillResolved:
        return skillWorkerTurnFor(home, d.skill, userMessage, recalledHere,
          model, client, run = skillRun, notify = notify)
      skillWorkerTurn(home, bundled, userMessage, recalledHere, model,
        client, run = skillRun, notify = notify)
  w.session.researchNames =
    proc(message: string): seq[string] {.closure.} =
      # S18: research detection reads the chosen skill when resolved.
      let d = decideFor(message, nil)
      if d.skillResolved:
        return if d.skill.len > 0: @[d.skill] else: @[]
      matchingSkillNames(home, bundled, message)
  w.afterTurn =
    proc(notify: Observer) {.closure.} =
      # `w` is a `var Waku` and cannot be captured; the report body is
      # read through the agent's own cell, which the turn sets just before
      # (spec 009 B).
      let reportBody = if cell.isNil: "" else: cell[]
      # Spec 018: what save_note saved this turn is memory
      # the turn handled, so consolidation must not extract
      # the same sentence from the chat row again.
      # OCR slice 6 (MEMORY): this turn's recalled text, by key. The
      # suppression cells (recalled, saved, decision) are cleared
      # only AFTER consolidation succeeds — clearing first (the old
      # order) lost the retry's suppression context when a write
      # failed midway. The MEMORY.md export runs on both paths, so a
      # consolidation failure never leaves a stale mirror; the
      # failure itself still propagates after the export.
      let key = currentTurnKey()
      let recalledHere = if key.len > 0:
                           recalledByTurn.getOrDefault(key, "")
                         else:
                           ""
      let recalled =
        if saved[].len > 0:
          (if recalledHere.len > 0: recalledHere & "\n" & saved[]
           else: saved[])
        else:
          recalledHere
      var fresh = 0
      try:
        fresh = consolidateIfDue(db, facts, episodes, client, smallModel,
          everyN, notify, reportBody, recalled)
      except CatchableError:
        # Export still runs (its own failure must not mask this one),
        # then the consolidation failure propagates as it always has.
        try:
          exportMarkdown(db, home)
        except CatchableError:
          discard
        raise
      if key.len > 0:
        recalledByTurn.del(key)
      decisionCache.computed = false
      decisionCache.turnKey = ""
      decisionCache.message = ""
      decisionCache.decision = TurnDecision()
      saved[] = ""
      if fresh > 0 and not notify.isNil:
        notify("consolidation", %*{"new_facts": fresh})
      exportMarkdown(db, home)
