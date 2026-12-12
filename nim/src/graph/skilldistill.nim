## Skill distillation by demonstration (experiment): turn successful
## loop executions of a text skill into signed step sequences and
## cluster them by consensus.
##
## The idea (user, 2026-12-12): instead of drafting a graph from
## SKILL.md prose alone, learn the procedure from executions that
## already succeeded — the trace is the observed program. One
## execution is an anecdote (exploration, retries, one-off detours);
## the sequence shared by several successful executions of the same
## skill is the procedure. This module is the deterministic core of
## that pipeline: step descriptors from trace events, a normalized
## signature, consensus clustering, and (S10) translation of a
## consensus cluster into a manifest. It deliberately knows nothing
## about matching skills to messages (that rule lives in
## `memory_live` and would cycle) or prompt text — callers supply
## the attributed skill per execution and the SKILL.md section
## prompts per llm step. Translation emits the manifest only:
## the usual `validateSkillGraph` + approve + rehearsal gates still
## decide whether it may install, and anything not emittable
## (loop-only tools, delegations) refuses with every step named.
##
## Honest limits of the current trace shape: llm response text and
## per-iteration prompts are not recorded, so replay-against-recorded
## -answers is impossible today; graph node events (triage/gather)
## are ignored here — loop steps are the `llm`, `tool` and
## `delegation` events only. Consecutive llm iterations collapse to
## one descriptor: iteration *counts* vary with tool latency and
## retries, the step kind sequence is the procedure.

import std/algorithm
import std/json
import std/strutils

import ../wire  # jget
import ./skillgraph  # skillToolNames, skillAbiVersion

type
  StepKind* = enum
    skLlm, skTool, skDelegate

  StepDesc* = object
    kind*: StepKind
    name*: string
      ## Tool name or delegation target; "" for llm steps. Never an
      ## argument or output value: a signature must be safe to print,
      ## commit in a test, and compare across executions that saw
      ## different user data.
    argKeys*: seq[string]
      ## Tool steps only (S10): the recorded argument KEY names,
      ## sorted — shape, not values, same rule as `name`. The
      ## signature ignores them; consensus intersects them and
      ## translation templates them, so a key that only some
      ## executions carried never reaches the manifest.

  ExecutionRecord* = object
    skill*: string
    steps*: seq[StepDesc]
      ## Normalized (consecutive llm steps collapsed).
    signature*: string

  ConsensusCluster* = object
    skill*: string
    signature*: string
    steps*: seq[StepDesc]
    count*: int
      ## Successful executions sharing this exact signature. >= 2 is
      ## a consensus candidate; 1 is an anecdote.

proc stepDescriptor*(e: JsonNode): tuple[ok: bool, step: StepDesc] =
  ## One trace event as a step, or `ok=false` when the event is not a
  ## loop step (graph node/route/lifecycle/span bookkeeping).
  let t = e.jget("type").getStr()
  case t
  of "llm":
    (true, StepDesc(kind: skLlm))
  of "tool":
    var argKeys: seq[string] = @[]
    let args = e.jget("args")
    if args.kind == JObject:
      for k, _ in args.pairs:
        argKeys.add(k)
      argKeys.sort()
    (true, StepDesc(kind: skTool, name: e.jget("tool").getStr(),
      argKeys: argKeys))
  of "delegation":
    (true, StepDesc(kind: skDelegate, name: e.jget("target").getStr()))
  else:
    (false, StepDesc())

proc executionSteps*(events: seq[JsonNode]): seq[StepDesc] =
  ## The normalized step sequence of one execution: step descriptors
  ## in order, consecutive llm steps collapsed into one.
  for e in events:
    let (ok, step) = stepDescriptor(e)
    if not ok:
      continue
    if step.kind == skLlm and result.len > 0 and
        result[^1].kind == skLlm:
      continue
    result.add(step)

proc signatureOf*(steps: seq[StepDesc]): string =
  ## The comparable form of a step sequence: `llm>tool:gmail_read>llm`.
  var parts: seq[string] = @[]
  for s in steps:
    case s.kind
    of skLlm: parts.add("llm")
    of skTool: parts.add("tool:" & s.name)
    of skDelegate: parts.add("delegate:" & s.name)
  result = parts.join(">")

proc isSuccessfulExecution*(events: seq[JsonNode], replied: bool): bool =
  ## The harvest filter: the turn answered something, no worker
  ## errored, and no tool call failed. A "success" with a failed tool
  ## step in its path may still be a fine answer, but its procedure
  ## is not clean enough to learn from — the next execution of the
  ## same skill gets its own vote instead.
  if not replied:
    return false
  for e in events:
    let t = e.jget("type").getStr()
    if t == "worker_error":
      return false
    if t == "tool" and e.hasKey("ok") and
        e.jget("ok").kind == JBool and not e.jget("ok").getBool():
      return false
  true

proc executionRecord*(skill: string, events: seq[JsonNode],
                      replied: bool):
    tuple[ok: bool, record: ExecutionRecord] =
  ## One attributed execution as steps + signature, when it passes
  ## the harvest filter. `ok=false` for executions that must not
  ## vote: unreplied, worker-errored, or with a failed tool step.
  if not isSuccessfulExecution(events, replied):
    return (false, ExecutionRecord())
  let steps = executionSteps(events)
  if steps.len == 0:
    # Answered without any loop step (a graph/quick path did the
    # work): there is no procedure here to learn, and an empty
    # signature would cluster unrelated step-free turns together.
    return (false, ExecutionRecord())
  (true, ExecutionRecord(skill: skill, steps: steps,
    signature: signatureOf(steps)))

proc intersectKeys(a, b: seq[string]): seq[string] =
  ## Key names present in every clustered execution at this step
  ## position (S10): the procedure's stable argument shape.
  for k in a:
    if k in b and k notin result:
      result.add(k)
  result.sort()

proc consensusClusters*(executions: seq[ExecutionRecord]):
    seq[ConsensusCluster] =
  ## Group executions by (skill, signature), keeping only consensus:
  ## signatures seen at least twice for the same skill. Sorted by
  ## count descending, then skill, then signature — deterministic
  ## output for reports and tests.
  var clusters: seq[ConsensusCluster] = @[]
  for ex in executions:
    var found = -1
    for i, c in clusters:
      if c.skill == ex.skill and c.signature == ex.signature:
        found = i
        break
    if found >= 0:
      inc clusters[found].count
      # Same signature => same step positions; fold this execution's
      # arg-key shape into the consensus intersection (S10).
      for j in 0 ..< min(clusters[found].steps.len, ex.steps.len):
        clusters[found].steps[j].argKeys = intersectKeys(
          clusters[found].steps[j].argKeys, ex.steps[j].argKeys)
    else:
      clusters.add(ConsensusCluster(skill: ex.skill,
        signature: ex.signature, steps: ex.steps, count: 1))
  result = @[]
  for c in clusters:
    if c.count >= 2:
      result.add(c)
  # Insertion sort by (-count, skill, signature); the list is tiny
  # (distinct procedures per skill), and a hand sort keeps imports
  # out of this core — same style as the canonical JSON writer.
  for i in 1 ..< result.len:
    var j = i
    while j > 0:
      let a = result[j - 1]
      let b = result[j]
      let bFirst = b.count > a.count or
        (b.count == a.count and (b.skill < a.skill or
          (b.skill == a.skill and b.signature < a.signature)))
      if not bFirst:
        break
      result[j - 1] = b
      result[j] = a
      dec j

proc hasToolSteps*(steps: seq[StepDesc]): bool =
  ## True when a consensus procedure contains tool steps. Subset
  ## tools translate (S10); loop-only tools refuse by name there —
  ## tool steps are never silently dropped either way.
  for s in steps:
    if s.kind == skTool:
      return true
  false

proc consensusToManifest*(cluster: ConsensusCluster,
    tasks: seq[string] = @[], prompts: seq[string] = @[]):
    tuple[ok: bool, manifest: JsonNode, problems: seq[string]] =
  ## S10: translate one consensus cluster into a manifest, step by
  ## step, deterministically. `prompts` are the caller's SKILL.md
  ## sections aligned by llm-step order; an llm step without one
  ## gets a generic continuation prompt (the approve rehearsal is
  ## the gate that can tell whether that was good enough). Tool
  ## args template every consensus arg key to the previous step's
  ## outKey — or `{{message}}` on a first-step tool: the recorded
  ## values are never read, only their key names ever shaped this.
  ## A tool outside the S9 subset catalog, or any delegation step,
  ## refuses the whole translation with every blocking step named;
  ## steps are never silently dropped. `name`/`tasks` come from the
  ## caller (frontmatter), never from the cluster alone.
  if cluster.steps.len == 0:
    return (false, newJObject(), @["consensus cluster for skill '" &
      cluster.skill & "' has no steps to emit"])
  for i, step in cluster.steps:
    case step.kind
    of skTool:
      if step.name notin skillToolNames:
        result.problems.add("step " & $(i + 1) & " calls tool '" &
          step.name & "': outside the worker subset catalog (" &
          skillToolNames.join(", ") & ")")
    of skDelegate:
      result.problems.add("step " & $(i + 1) & " delegates to '" &
        step.name & "': delegation steps have no manifest kind")
    of skLlm:
      discard
  if result.problems.len > 0:
    return (false, newJObject(), result.problems)

  var nodes: seq[JsonNode] = @[]
  var prevOut = ""
  var llmIdx = 0
  for i, step in cluster.steps:
    let isLast = i == cluster.steps.len - 1
    let outKey = if isLast: "reply" else: "out" & $(i + 1)
    case step.kind
    of skLlm:
      var inKeys = @["message"]
      if prevOut.len > 0:
        inKeys.add(prevOut)
      var prompt = if llmIdx < prompts.len: prompts[llmIdx].strip()
        else: "Follow the skill procedure for this step."
      inc llmIdx
      if prompt.len == 0:
        prompt = "Follow the skill procedure for this step."
      for key in inKeys:
        let ph = "{{" & key & "}}"
        if ph notin prompt:
          prompt.add(" " & ph)
      nodes.add(%*{"name": "llm" & $(i + 1), "kind": "llm",
        "inKeys": inKeys, "outKey": outKey, "needs": ["llm"],
        "prompt": prompt})
    of skTool:
      var args = newJObject()
      var inKeys: seq[string] = @[]
      if step.argKeys.len > 0:
        let sourceKey = if prevOut.len > 0: prevOut else: "message"
        for k in step.argKeys:
          args[k] = %("{{" & sourceKey & "}}")
        inKeys = @[sourceKey]
      nodes.add(%*{"name": "tool_" & step.name & "_" & $(i + 1),
        "kind": "tool", "tool": step.name, "args": args,
        "inKeys": inKeys, "outKey": outKey, "needs": ["tool"]})
    of skDelegate:
      discard  # refused above; unreachable
    prevOut = outKey
  result = (true, %*{"name": cluster.skill, "abi": skillAbiVersion,
    "tasks": tasks, "nodes": nodes}, @[])

proc skillBodySections*(body: string): seq[string] =
  ## The prompt sections of a skill body (S11): split on `## `
  ## heading lines (kept at the head of their section, `###` stays
  ## inside), intro text before the first heading first. Sections
  ## are stripped and blank ones dropped, so a headingless body is
  ## one section and a blank body is none. Alignment to llm steps
  ## is by order, in `consensusToManifest`.
  var current = ""
  for line in body.splitLines():
    if line.startsWith("## "):
      if current.strip().len > 0:
        result.add(current.strip())
      current = line
    else:
      if current.len > 0:
        current.add("\n")
      current.add(line)
  if current.strip().len > 0:
    result.add(current.strip())

proc distilledManifestFor*(events: seq[JsonNode], stampName,
    manifestName, bodyHash: string, tasks: seq[string] = @[],
    prompts: seq[string] = @[]):
    tuple[ok: bool, manifest: JsonNode, problems: seq[string]] =
  ## S11: harvest this skill's attributed successes from raw trace
  ## events and translate the best translatable consensus cluster.
  ## Attribution is the S8 stamp `stampName@bodyHash` on
  ## `turn_start`: an execution only votes when the body it
  ## demonstrated hashes to `bodyHash` — the caller passes the hash
  ## of the CURRENT body, so stale-body executions never vote.
  ## Unclosed turns and empty replies never vote either; the
  ## harvest filter (S10) judges the rest. Clusters are tried in
  ## consensus order (most-voted first); the first that translates
  ## wins, and when none does the top cluster's reasons are
  ## returned for the report. `manifestName` labels the records
  ## (and therefore the manifest `name`), `stampName` matches.
  let wantedStamp = stampName & "@" & bodyHash
  var executions: seq[ExecutionRecord] = @[]
  var current: seq[JsonNode] = @[]
  var attributed = false
  var inTurn = false
  for ev in events:
    if ev.kind != JObject:
      continue
    let kind = ev.jget("type").getStr()
    if kind == "turn_start":
      current = @[]
      inTurn = true
      attributed = false
      let stamps = ev.jget("skills")
      if stamps.kind == JArray:
        for s in stamps:
          if s.kind == JString and s.getStr() == wantedStamp:
            attributed = true
    elif inTurn:
      if kind == "turn_end":
        let reply = ev.jget("reply")
        if attributed and reply.kind == JString and
            reply.getStr().strip().len > 0:
          let (okRec, rec) = executionRecord(manifestName, current,
            replied = true)
          if okRec:
            executions.add(rec)
        inTurn = false
        current = @[]
        attributed = false
      elif kind != "text":
        current.add(ev)
  let clusters = consensusClusters(executions)
  if clusters.len == 0:
    return (false, newJObject(), @["no consensus execution for skill '" &
      stampName & "' at body " & bodyHash])
  for cluster in clusters:
    let (okT, manifest, problems) = consensusToManifest(cluster,
      tasks, prompts)
    if okT:
      return (true, manifest, @[])
    if result.problems.len == 0:
      result.problems = problems
  (false, newJObject(), result.problems)
