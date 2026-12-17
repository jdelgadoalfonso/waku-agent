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
## When no exact-signature cluster translates, S12 subsequence
## alignment offers shared candidates (a step sequence at least 2
## executions carry with no tool/delegation omitted between its
## bound steps, none before the first bound step, and none after
## the last bound step; llm steps outside the bound steps are
## tolerated anywhere); steps outside the candidate are divergent
## branch behavior, left for later router induction — never
## silently claimed as covered.
##
## Honest limits of the current trace shape: llm response text is
## recorded only as a bounded excerpt (<=1000 runes, flagged
## `reply_truncated` when cut) and per-iteration prompts are not
## recorded, so replay-against-recorded-answers is impossible
## today; graph node events (triage/gather)
## are ignored here — loop steps are the `llm`, `tool` and
## `delegation` events only. Consecutive llm iterations collapse to
## one descriptor: iteration *counts* vary with tool latency and
## retries, the step kind sequence is the procedure.

import std/algorithm
import std/json
import std/strutils

import ../wire  # jget
import ./skillgraph  # skillToolNames, skillAbiVersion, skillGraphProblems

type
  StepKind* = enum
    skLlm, skTool, skDelegate

  LitArg* = object
    key*: string
    value*: JsonNode
      ## S17: one closed-shape constant candidate captured at
      ## harvest for a tool arg key — a 1..32 char string over
      ## [A-Za-z0-9_.-], or a number/bool scalar (objects and
      ## arrays never). Emission literalizes a key only when the
      ## cluster intersection (every execution, same value) keeps
      ## it; signatures never carry it.

  ProvSrc* = enum
    psMessage, psStepArg, psStepOutput, psStepLlmText, psTruncated
      ## Where one tool arg's recorded value came from, by
      ## whole-value or substring match against earlier sources
      ## (provenance slice). psTruncated: no match, but an earlier
      ## source was truncated (excerpt cut, args stringified), so
      ## absence cannot be told from a true constant.

  ProvArg* = object
    key*: string
    src*: ProvSrc
    step*: int
      ## Collapsed-step index of the source (-1 for psMessage:
      ## the user message is not a step; -1 for psTruncated).
    exact*: bool
      ## True when the arg value equalled the whole source. A
      ## substring hit proves derivation but no manifest node can
      ## express the extraction, so emission refuses those (for
      ## step outputs/llm text) instead of substituting the blob.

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
      ## signature ignores them; consensus intersects them, so a
      ## key that only some executions carried never reaches the
      ## manifest. Translation templates an intersected key from
      ## the previous outKey unless S17 literalizes it (litArgs).
    litArgs*: seq[LitArg]
      ## Tool steps only (S17): the closed-shape constant
      ## candidates this single execution carried, sorted by key.
      ## Consensus folds them by intersection (same key, same
      ## candidate value in every execution); the signature still
      ## ignores them entirely.
    provArgs*: seq[ProvArg]
      ## Tool steps only: per-arg provenance classified at harvest
      ## (value-free like litArgs: source kind + step index, never
      ## the matched text). An arg with no entry matched no source
      ## (constant candidate, or provenance lost to truncation).

  ExecutionRecord* = object
    skill*: string
    steps*: seq[StepDesc]
      ## Normalized (consecutive llm steps collapsed).
    signature*: string
    message*: string
      ## S13b: the turn's user message. The harvest sets it from
      ## `turn_start`; direct records may set it too. "" when
      ## unknown — token-guard induction then finds nothing.

  ConsensusCluster* = object
    skill*: string
    signature*: string
    steps*: seq[StepDesc]
    count*: int
      ## Successful executions sharing this exact signature. >= 2 is
      ## a consensus candidate; 1 is an anecdote.
    argTaints*: seq[seq[string]]
      ## Per step position: arg keys whose value matched a data
      ## source (message, prior args/outputs, prior llm text) in at
      ## least one clustered execution (provenance slice). Emission
      ## never literalizes a tainted key, however unanimous the
      ## constant looks — one execution drew it from user data.

proc isClosedString(s: string): bool =
  ## S17 closed shape for strings: length 1..32 over [A-Za-z0-9_.-].
  ## Anything else (empty, longer, spaces, other punctuation,
  ## non-ASCII) is never a literal candidate.
  if s.len < 1 or s.len > 32:
    return false
  for c in s:
    if c notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_', '.', '-'}:
      return false
  true

proc isConstantCandidate(v: JsonNode): bool =
  ## S17: strings of the closed shape, plus number/bool scalars.
  ## Objects, arrays and null never literalize.
  case v.kind
  of JString: isClosedString(v.getStr())
  of JInt, JFloat, JBool: true
  else: false

proc sameConstant(a, b: JsonNode): bool =
  ## Candidate equality, kind-sensitive so a literal keeps its
  ## JSON type (3 the int never equals "3" or 3.0 here).
  if a.kind != b.kind:
    return false
  case a.kind
  of JString: a.getStr() == b.getStr()
  of JInt: a.getInt() == b.getInt()
  of JFloat: a.getFloat() == b.getFloat()
  of JBool: a.getBool() == b.getBool()
  else: false

proc intersectLiterals(a, b: seq[LitArg]): seq[LitArg] =
  ## S17 cluster fold: entries every execution carries with the
  ## same candidate value. A key missing anywhere, or carried
  ## with a different/non-candidate value anywhere, drops out
  ## and templates at emission exactly as S10.
  for la in a:
    for lb in b:
      if lb.key == la.key and sameConstant(la.value, lb.value):
        var seen = false
        for r in result:
          if r.key == la.key:
            seen = true
        if not seen:
          result.add(la)
        break

proc intersectProvenance(a, b: seq[ProvArg]): seq[ProvArg] =
  ## Provenance fold: entries every execution carries identically
  ## (key, source, source step). Anything less is not a proven
  ## source emission may template from.
  for pa in a:
    for pb in b:
      if pb.key == pa.key and pb.src == pa.src and
          pb.step == pa.step and pb.exact == pa.exact:
        if pa notin result:
          result.add(pa)
        break

proc provKeysOf(step: StepDesc): seq[string] =
  for p in step.provArgs:
    result.add(p.key)

proc unionKeys(a, b: seq[string]): seq[string] =
  result = a
  for k in b:
    if k notin result:
      result.add(k)
  result.sort()

proc scalarCopy(v: JsonNode): JsonNode =
  ## A fresh scalar node for emission, so a manifest never aliases
  ## the cluster's captured JsonNode; type preserved exactly.
  case v.kind
  of JString: %v.getStr()
  of JInt: %v.getInt()
  of JFloat: %v.getFloat()
  of JBool: %v.getBool()
  else: v

proc stepDescriptor*(e: JsonNode): tuple[ok: bool, step: StepDesc] =
  ## One trace event as a step, or `ok=false` when the event is not a
  ## loop step (graph node/route/lifecycle/span bookkeeping).
  let t = e.jget("type").getStr()
  case t
  of "llm":
    (true, StepDesc(kind: skLlm))
  of "tool":
    var argKeys: seq[string] = @[]
    var litArgs: seq[LitArg] = @[]
    let args = e.jget("args")
    if args.kind == JObject:
      for k, v in args.pairs:
        argKeys.add(k)
        if isConstantCandidate(v):
          litArgs.add(LitArg(key: k, value: v))
      argKeys.sort()
      for i in 1 ..< litArgs.len:
        let x = litArgs[i]
        var j = i - 1
        while j >= 0 and litArgs[j].key > x.key:
          litArgs[j + 1] = litArgs[j]
          dec j
        litArgs[j + 1] = x
    (true, StepDesc(kind: skTool, name: e.jget("tool").getStr(),
      argKeys: argKeys, litArgs: litArgs))
  of "delegation":
    (true, StepDesc(kind: skDelegate, name: e.jget("target").getStr()))
  else:
    (false, StepDesc())

proc classifyProvenance(e: JsonNode, message: string,
    priorArgs: seq[tuple[step: int, args: JsonNode]],
    priorOutputs: seq[tuple[step: int, text: string]],
    llmTexts: seq[string], sourcesIncomplete: bool): seq[ProvArg] =
  ## Provenance of each arg of tool event `e`, matched against
  ## sources strictly before it in two phases — whole-value
  ## equality across ALL sources first (message, prior tool
  ## args, prior tool outputs, prior llm excerpts, in that
  ## priority), substring only afterwards — so weak substring
  ## evidence can never shadow a proven exact copy. Guard
  ## rails: substring matches need 4+ chars; prior-arg equality
  ## counts only for distinctive strings (4+ chars), never for
  ## repeated scalar defaults (5, true, 'all') that independent
  ## calls share by convention. No match leaves no entry, unless
  ## an earlier source was truncated (`sourcesIncomplete`): then
  ## a constant-shaped candidate records psTruncated instead —
  ## absence from a cut source is unknown, not constant.
  let args = e.jget("args")
  if args.kind != JObject:
    return
  for k, v in args.pairs:
    var found: ProvArg
    var hit = false
    let s = if v.kind == JString: v.getStr() else: ""
    # Phase 1: whole-value equality, source priority order.
    if v.kind == JString and message.len > 0 and s == message:
      found = ProvArg(key: k, src: psMessage, step: -1, exact: true)
      hit = true
    if not hit and v.kind == JString and s.len >= 4:
      for (st, pa) in priorArgs:
        for _, pv in pa.pairs:
          if pv == v:
            found = ProvArg(key: k, src: psStepArg, step: st,
              exact: true)
            hit = true
            break
        if hit:
          break
    if not hit and v.kind == JString:
      for (st, text) in priorOutputs:
        if text == s:
          found = ProvArg(key: k, src: psStepOutput, step: st,
            exact: true)
          hit = true
          break
      if not hit:
        for st, text in llmTexts:
          if text.len > 0 and text == s:
            found = ProvArg(key: k, src: psStepLlmText, step: st,
              exact: true)
            hit = true
            break
    # Phase 2: substring, same priority order.
    if not hit and v.kind == JString and s.len >= 4:
      if message.len > 0 and s in message:
        found = ProvArg(key: k, src: psMessage, step: -1)
        hit = true
      if not hit:
        for (st, pa) in priorArgs:
          for _, pv in pa.pairs:
            if pv.kind == JString and s in pv.getStr():
              found = ProvArg(key: k, src: psStepArg, step: st)
              hit = true
              break
          if hit:
            break
      if not hit:
        for (st, text) in priorOutputs:
          if s in text:
            found = ProvArg(key: k, src: psStepOutput, step: st)
            hit = true
            break
      if not hit:
        for st, text in llmTexts:
          if text.len > 0 and s in text:
            found = ProvArg(key: k, src: psStepLlmText, step: st)
            hit = true
            break
    if not hit and sourcesIncomplete and isConstantCandidate(v):
      found = ProvArg(key: k, src: psTruncated, step: -1)
      hit = true
    if hit:
      result.add(found)
  result.sort(proc(a, b: ProvArg): int = cmp(a.key, b.key))

proc executionSteps*(events: seq[JsonNode],
                     message: string = ""): seq[StepDesc] =
  ## The normalized step sequence of one execution: step descriptors
  ## in order, consecutive llm steps collapsed into one. Tool steps
  ## carry arg provenance classified against the sources before
  ## them (message, prior tool args/outputs, prior llm excerpts
  ## merged per collapsed llm step); `message` is the turn's user
  ## message when the caller has it (harvest), else "".
  var llmTexts: seq[string] = @[]
    ## reply excerpts per collapsed step index, "" for non-llm steps
  var priorArgs: seq[tuple[step: int, args: JsonNode]] = @[]
  var priorOutputs: seq[tuple[step: int, text: string]] = @[]
  var sourcesIncomplete = false
    ## an earlier llm excerpt was cut or a prior tool's args were
    ## stringified by the trace cap: later misses are unknown,
    ## not constant (the flags are consumed here, at harvest)
  for e in events:
    let (ok, step) = stepDescriptor(e)
    if not ok:
      continue
    if e.jget("reply_truncated").getBool(false):
      sourcesIncomplete = true
    if step.kind == skLlm and result.len > 0 and
        result[^1].kind == skLlm:
      let ex = e.jget("reply_excerpt").getStr("")
      if ex.len > 0:
        if llmTexts[^1].len > 0:
          llmTexts[^1].add("\n")
        llmTexts[^1].add(ex)
      continue
    var st = step
    if st.kind == skTool:
      st.provArgs = classifyProvenance(e, message, priorArgs,
        priorOutputs, llmTexts, sourcesIncomplete)
    result.add(st)
    llmTexts.add(if st.kind == skLlm:
      e.jget("reply_excerpt").getStr("") else: "")
    if st.kind == skTool:
      if e.jget("args_truncated").getBool(false):
        sourcesIncomplete = true
      let a = e.jget("args")
      if a.kind == JObject:
        priorArgs.add((result.len - 1, a))
      let outText = e.jget("output").getStr("")
      if outText.len > 0:
        priorOutputs.add((result.len - 1, outText))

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
                      replied: bool, message: string = ""):
    tuple[ok: bool, record: ExecutionRecord] =
  ## One attributed execution as steps + signature, when it passes
  ## the harvest filter. `ok=false` for executions that must not
  ## vote: unreplied, worker-errored, or with a failed tool step.
  if not isSuccessfulExecution(events, replied):
    return (false, ExecutionRecord())
  let steps = executionSteps(events, message)
  if steps.len == 0:
    # Answered without any loop step (a graph/quick path did the
    # work): there is no procedure here to learn, and an empty
    # signature would cluster unrelated step-free turns together.
    return (false, ExecutionRecord())
  (true, ExecutionRecord(skill: skill, steps: steps,
    signature: signatureOf(steps), message: message))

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
        clusters[found].steps[j].litArgs = intersectLiterals(
          clusters[found].steps[j].litArgs, ex.steps[j].litArgs)
        if j < clusters[found].argTaints.len:
          clusters[found].argTaints[j] = unionKeys(
            clusters[found].argTaints[j], provKeysOf(ex.steps[j]))
        clusters[found].steps[j].provArgs = intersectProvenance(
          clusters[found].steps[j].provArgs, ex.steps[j].provArgs)
    else:
      var taints: seq[seq[string]] = @[]
      for s in ex.steps:
        taints.add(provKeysOf(s))
      clusters.add(ConsensusCluster(skill: ex.skill,
        signature: ex.signature, steps: ex.steps,
        argTaints: taints, count: 1))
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
  ## outKey — or `{{message}}` on a first-step tool — except a key
  ## S17 literalizes: when the cluster's folded litArgs carry the
  ## key (every execution had the same closed-shape constant),
  ## the literal value is emitted verbatim instead. Varying,
  ## long, spacey and nested values never literalize. Signatures
  ## still carry key names only; inKeys always declares the
  ## source key either way (post-V4, even for literal/no args).
  ## Provenance: an arg whose folded provenance is unanimous
  ## templates from its true source key instead of the whole
  ## previous output; a prior-arg source refuses by name (no
  ## manifest node carries an earlier tool's arguments); and a
  ## constant literalizes only when no clustered execution drew
  ## it from a data source (cluster taint) — coincidentally
  ## repeated user data templates like everything unproven.
  ## A tool outside the S9 subset catalog, or any delegation step,
  ## refuses the whole translation with every blocking step named;
  ## steps are never silently dropped. `name`/`tasks` come from the
  ## caller (frontmatter), never from the cluster alone. The
  ## emitted manifest is then gated by `skillGraphProblems`: a
  ## cluster whose only translation the validator refuses (tool-
  ## only shape reading no {{message}}, a foreign {{placeholder}}
  ## in a prompt section, a non-slug name) comes back not-ok with
  ## the validator's reasons named, never ok=true uninstallable.
  if cluster.steps.len == 0:
    return (false, newJObject(), @["consensus cluster for skill '" &
      cluster.skill & "' has no steps to emit"])
  ## Prior-arg refusal lives here, at emission, on folded provenance:
  ## unanimity across the cluster is the predicate, so a per-execution
  ## support-level skip would decide before the fold exists and would
  ## break exact/aligned parity. A cluster whose folded provenance
  ## carries psStepArg refuses by name below; non-unanimous entries
  ## drop out of the fold and template legacy with literalization
  ## still vetoed by argTaints.
  for i, step in cluster.steps:
    case step.kind
    of skTool:
      if step.name notin skillToolNames:
        result.problems.add("step " & $(i + 1) & " calls tool '" &
          step.name & "': outside the worker subset catalog (" &
          skillToolNames.join(", ") & ")")
      for k in step.argKeys:
        for p in step.provArgs:
          if p.key != k:
            continue
          if p.src == psStepArg:
            result.problems.add("step " & $(i + 1) & " arg '" & k &
              "': value came from step " & $(p.step + 1) &
              "'s arguments, which no manifest node carries")
          elif p.src in {psStepOutput, psStepLlmText} and
              not p.exact:
            result.problems.add("step " & $(i + 1) & " arg '" & k &
              "': value was extracted from step " &
              $(p.step + 1) & "'s " &
              (if p.src == psStepOutput: "output" else: "llm text") &
              ", which no manifest node can express")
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
      # The source key is always declared, even for a no-arg call
      # (argKeys empty): omitting it leaves the previous node
      # outKey unread, and the S3 dead-outKey rule then refuses
      # the whole manifest at the S11 gate (stage-B shape).
      let sourceKey = if prevOut.len > 0: prevOut else: "message"
      var inKeys = @[sourceKey]
      for k in step.argKeys:
        var prov: ProvArg
        var hasProv = false
        for p in step.provArgs:
          if p.key == k:
            prov = p
            hasProv = true
            break
        var literal = false
        if not hasProv and not (i < cluster.argTaints.len and
            k in cluster.argTaints[i]):
          for la in step.litArgs:
            if la.key == k:
              args[k] = scalarCopy(la.value)
              literal = true
              break
        if not literal:
          var srcKey = sourceKey
          if hasProv:
            case prov.src
            of psMessage:
              srcKey = "message"
            of psStepOutput, psStepLlmText:
              srcKey = "out" & $(prov.step + 1)
            of psStepArg, psTruncated:
              discard  # prior-arg refused in pre-pass; truncated
              # keeps the legacy source key (unknown, never proven)
          args[k] = %("{{" & srcKey & "}}")
          if srcKey notin inKeys:
            inKeys.add(srcKey)
      nodes.add(%*{"name": "tool_" & step.name & "_" & $(i + 1),
        "kind": "tool", "tool": step.name, "args": args,
        "inKeys": inKeys, "outKey": outKey, "needs": ["tool"]})
    of skDelegate:
      discard  # refused above; unreachable
    prevOut = outKey
  let manifest = %*{"name": cluster.skill, "abi": skillAbiVersion,
    "tasks": tasks, "nodes": nodes}
  let gateProblems = skillGraphProblems(manifest)
  if gateProblems.len > 0:
    return (false, newJObject(), gateProblems)
  result = (true, manifest, @[])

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

proc stepSignatureKey(s: StepDesc): string =
  case s.kind
  of skLlm: "llm"
  of skTool: "tool:" & s.name
  of skDelegate: "delegate:" & s.name

proc lcsSteps(a, b: seq[StepDesc]): seq[StepDesc] =
  ## Longest common subsequence by step key (kind+name), classic DP.
  ## Backtrack ties skip `a`'s step first (`>=`), so the result is
  ## deterministic for a given pair order.
  let n = a.len
  let m = b.len
  var dp = newSeq[seq[int]](n + 1)
  for i in 0 .. n:
    dp[i] = newSeq[int](m + 1)
  for i in 1 .. n:
    for j in 1 .. m:
      if stepSignatureKey(a[i - 1]) == stepSignatureKey(b[j - 1]):
        dp[i][j] = dp[i - 1][j - 1] + 1
      else:
        dp[i][j] = max(dp[i - 1][j], dp[i][j - 1])
  var i = n
  var j = m
  while i > 0 and j > 0:
    if stepSignatureKey(a[i - 1]) == stepSignatureKey(b[j - 1]):
      result.add(a[i - 1])
      dec i
      dec j
    elif dp[i - 1][j] >= dp[i][j - 1]:
      dec i
    else:
      dec j
  for k in 0 ..< result.len div 2:
    swap(result[k], result[result.len - 1 - k])

proc greedyEmbed(candidate, execSteps: seq[StepDesc],
    stop: int): seq[int] =
  ## Greedy earliest embedding of `candidate` within
  ## `execSteps[0..<stop]`; @[] when it does not fit.
  var start = 0
  for cs in candidate:
    var found = -1
    for idx in start ..< stop:
      if stepSignatureKey(execSteps[idx]) == stepSignatureKey(cs):
        found = idx
        break
    if found < 0:
      return @[]
    result.add(found)
    start = found + 1

proc embeddingPositions(candidate, execSteps: seq[StepDesc]): seq[int] =
  ## Embed `candidate` in one execution. A candidate ending in an
  ## llm step binds that final step to the execution's LAST llm
  ## step (suffix binding): the candidate steps before it greedily
  ## embed in `execSteps[0..<lastLlm]`, and @[] is returned when
  ## that prefix cannot embed there — any tool/delegation sitting
  ## between the bound prefix and the final llm is an interior
  ## omission. Candidates ending in a tool/delegation step keep
  ## pure greedy-earliest binding. Candidates here are always
  ## length >= 2, so an empty result unambiguously means no match.
  if candidate.len == 0:
    return @[]
  if candidate[^1].kind == skLlm:
    var lastLlm = -1
    for i in 0 ..< execSteps.len:
      if execSteps[i].kind == skLlm:
        lastLlm = i
    if lastLlm < 0:
      return @[]
    result = greedyEmbed(candidate[0 ..< candidate.len - 1],
      execSteps, lastLlm)
    if result.len != candidate.len - 1:
      return @[]
    result.add(lastLlm)
    return result
  result = greedyEmbed(candidate, execSteps, execSteps.len)

proc suffixEmbeds(candidate, execSteps: seq[StepDesc], ci, si: int): bool =
  ## True when candidate[ci..<] still embeds as a subsequence in
  ## execSteps[si..<]. Greedy earliest matching decides existence;
  ## an alternative embedding needs no more than that.
  var j = si
  for i in ci ..< candidate.len:
    var found = false
    while j < execSteps.len:
      if stepSignatureKey(execSteps[j]) ==
          stepSignatureKey(candidate[i]):
        found = true
        inc j
        break
      inc j
    if not found:
      return false
  result = true

proc translateProvArgs(provArgs: seq[ProvArg],
    emb: seq[int]): seq[ProvArg] =
  ## Candidate-coordinate provenance for one aligned supporter.
  ## Message and truncated provenance are step-independent and keep
  ## their entry. Prior-arg, step-output and llm-text provenance
  ## survives only when its donor step is itself a bound candidate
  ## step, remapped to that candidate position; an unbound donor
  ## drops to legacy templating (the taint union in `argTaints` still
  ## preserves the literal veto). Prior-arg survivors are refused at
  ## emission by `consensusToManifest`, exactly as on the exact path.
  for pa in provArgs:
    case pa.src
    of psMessage, psTruncated:
      result.add(pa)
    of psStepArg, psStepOutput, psStepLlmText:
      for k, e in emb:
        if e == pa.step:
          result.add(ProvArg(key: pa.key, src: pa.src, step: k,
            exact: pa.exact))
          break

proc sameFoldLitArgs(a, b: seq[LitArg]): bool =
  if a.len != b.len:
    return false
  for la in a:
    var matched = false
    for lb in b:
      if lb.key == la.key and sameConstant(la.value, lb.value):
        matched = true
        break
    if not matched:
      return false
  result = true

proc sameFoldProvArgs(a, b: seq[ProvArg]): bool =
  if a.len != b.len:
    return false
  for pa in a:
    var matched = false
    for pb in b:
      if pb.key == pa.key and pb.src == pa.src and
          pb.step == pa.step and pb.exact == pa.exact:
        matched = true
        break
    if not matched:
      return false
  result = true

proc sameFold(a, b: StepDesc, emb: seq[int]): bool =
  ## The fold support counting would consume if this step were the
  ## bound occurrence: argKeys, literal candidates, raw provenance
  ## taint keys, and the candidate-coordinate translated provenance
  ## (key/src/step/exact). Two occurrences with the same fold are
  ## interchangeable for support purposes (an identical retry); any
  ## other fold difference is not.
  proc sortedKeys(keys: seq[string]): seq[string] =
    result = keys
    result.sort()
  sortedKeys(a.argKeys) == sortedKeys(b.argKeys) and
    sameFoldLitArgs(a.litArgs, b.litArgs) and
    sortedKeys(provKeysOf(a)) == sortedKeys(provKeysOf(b)) and
    sameFoldProvArgs(translateProvArgs(a.provArgs, emb),
      translateProvArgs(b.provArgs, emb))

proc hasAmbiguousBinding(candidate, execSteps: seq[StepDesc],
    emb: seq[int]): bool =
  ## True when a bound tool/delegation step could equally be a
  ## later occurrence of the same tool whose fold differs (including
  ## candidate-coordinate translated provenance), with the
  ## remaining candidate steps still embedding after it: the
  ## greedy binding then silently picks which occurrence's args
  ## fold, and an ambiguous execution must not support. Llm steps
  ## are exempt — their folds are empty and a repeated llm step
  ## (trailing replies) changes nothing downstream. A repeat
  ## whose fold matches the bound step, or after which the rest
  ## of the candidate no longer embeds, stays benign.
  for pos in 0 ..< candidate.len:
    if candidate[pos].kind == skLlm:
      continue
    let prevBound = if pos > 0: emb[pos - 1] else: -1
    for alt in prevBound + 1 ..< execSteps.len:
      if alt == emb[pos]:
        continue
      if stepSignatureKey(execSteps[alt]) !=
          stepSignatureKey(execSteps[emb[pos]]):
        continue
      if sameFold(execSteps[alt], execSteps[emb[pos]], emb):
        continue
      if suffixEmbeds(candidate, execSteps, pos + 1, alt + 1):
        return true
  result = false

proc alignedClusters*(executions: seq[ExecutionRecord]):
    seq[ConsensusCluster] =
  ## S12: shared subsequences across executions of one skill.
  ## Candidates are the pairwise LCS results (length >= 2, never an
  ## exact execution signature — exact clusters are tried first),
  ## kept when a strict majority of the windowed executions
  ## carry them as a subsequence with full coverage: no
  ## tool/delegation step omitted between its bound steps, none
  ## before the first bound step, and none after the last bound
  ## step; llm steps outside the bound steps are tolerated anywhere.
  ## An execution that detours around an interior, prefix or
  ## trailing tool does not support the candidate, because emission
  ## would template the bound steps as if they followed each other
  ## directly.
  ## Binding follows `embeddingPositions`: a candidate ending in an
  ## llm step binds that final llm to the execution's LAST llm (so
  ## a tool/delegation between the bound prefix and that final llm
  ## is an interior omission), while candidates ending in a
  ## tool/delegation step greedily bind earliest.
  ## Support also requires the embedding to reach the execution
  ## end modulo llm steps: any tool/delegation step after the last
  ## bound embedding position (`emb[^1]`) disqualifies. Llm steps
  ## after it (the reply) are tolerated. For llm-ending candidates
  ## suffix binding already binds the last llm, so only tools after
  ## that last llm trigger; for tool/delegation-ending candidates
  ## any later tool round triggers.
  ## Support also requires the embedding to start at the execution
  ## start modulo llm steps: any tool/delegation step before the
  ## first bound embedding position (`emb[0]`) disqualifies. Llm
  ## steps before it (preamble iterations) are tolerated.
  ## Support also requires the bound embedding to be
  ## unambiguous at every tool/delegation step: when another
  ## occurrence of the same tool could take that step (the
  ## remaining candidate still embeds after it) with a different
  ## fold, the greedy pick would silently choose which
  ## occurrence's args fold, so the execution does not support.
  ## Ranked by support descending, length descending, tool-step
  ## count descending (the more specific procedure wins ties over
  ## a bare llm chain), then skill/signature ascending. Arg keys
  ## intersect across supporting executions at their bound
  ## embedding positions (suffix binding for a final llm, greedy
  ## earliest otherwise), and S17 constant candidates fold by
  ## the same intersection there (identical closed-shape value
  ## at the embedding in every supporting execution literalizes;
  ## anything else templates). Provenance folds the same way after
  ## translation into candidate coordinates: unanimous message
  ## provenance and unanimous donor-step provenance whose donor is
  ## itself a bound candidate step survive (the donor remapped to
  ## its candidate position; prior-arg donors too, so emission
  ## refuses them by name); unbound-donor sources drop to legacy
  ## templating while their taint stays. Work is
  ## bounded: only the newest 48
  ## executions of a skill take part. Bare all-llm candidates need
  ## length >= 3: `llm>llm` is a subsequence of nearly every
  ## multi-step execution and would outrank real procedures on
  ## support alone.
  proc toolCount(c: ConsensusCluster): int =
    for s in c.steps:
      if s.kind == skTool:
        inc result
  proc before(a, b: ConsensusCluster): bool =
    if a.count != b.count:
      return a.count > b.count
    if a.steps.len != b.steps.len:
      return a.steps.len > b.steps.len
    if toolCount(a) != toolCount(b):
      return toolCount(a) > toolCount(b)
    if a.skill != b.skill:
      return a.skill < b.skill
    a.signature < b.signature

  var skills: seq[string] = @[]
  var groups: seq[seq[ExecutionRecord]] = @[]
  for ex in executions:
    var gi = -1
    for i, s in skills:
      if s == ex.skill:
        gi = i
        break
    if gi < 0:
      skills.add(ex.skill)
      groups.add(@[])
      gi = groups.len - 1
    groups[gi].add(ex)
  for gi, groupAll in groups:
    var group = groupAll
    if group.len > 48:
      group = group[group.len - 48 .. ^1]
    if group.len < 2:
      continue
    var exactSigs: seq[string] = @[]
    for ex in group:
      if ex.signature notin exactSigs:
        exactSigs.add(ex.signature)
    var candSigs: seq[string] = @[]
    var candSteps: seq[seq[StepDesc]] = @[]
    for i in 0 ..< group.len:
      for j in i + 1 ..< group.len:
        let l = lcsSteps(group[i].steps, group[j].steps)
        if l.len < 2:
          continue
        if l.len == 2:
          var hasNonLlm = false
          for s in l:
            if s.kind != skLlm:
              hasNonLlm = true
          if not hasNonLlm:
            continue
        let sig = signatureOf(l)
        if sig in exactSigs or sig in candSigs:
          continue
        candSigs.add(sig)
        candSteps.add(l)
    for ci, sig in candSigs:
      let cand = candSteps[ci]
      var support = 0
      var argKeys: seq[seq[string]] = @[]
      var litArgs: seq[seq[LitArg]] = @[]
      var argTaints: seq[seq[string]] = @[]
      var provArgs: seq[seq[ProvArg]] = @[]
      for pos in 0 ..< cand.len:
        argKeys.add(@[])
        litArgs.add(@[])
        argTaints.add(@[])
        provArgs.add(@[])
      var first = true
      for ex in group:
        let emb = embeddingPositions(cand, ex.steps)
        if emb.len != cand.len:
          continue
        var interiorOmission = false
        for p in 0 ..< emb.len - 1:
          for k in emb[p] + 1 ..< emb[p + 1]:
            if ex.steps[k].kind in {skTool, skDelegate}:
              interiorOmission = true
              break
          if interiorOmission:
            break
        if interiorOmission:
          continue
        var prefixTool = false
        for k in 0 ..< emb[0]:
          if ex.steps[k].kind in {skTool, skDelegate}:
            prefixTool = true
            break
        if prefixTool:
          continue
        var trailingTool = false
        for k in emb[^1] + 1 ..< ex.steps.len:
          if ex.steps[k].kind in {skTool, skDelegate}:
            trailingTool = true
            break
        if trailingTool:
          continue
        if hasAmbiguousBinding(cand, ex.steps, emb):
          continue
        inc support
        if first:
          for pos in 0 ..< cand.len:
            argKeys[pos] = ex.steps[emb[pos]].argKeys
            litArgs[pos] = ex.steps[emb[pos]].litArgs
            argTaints[pos] = provKeysOf(ex.steps[emb[pos]])
            provArgs[pos] = translateProvArgs(
              ex.steps[emb[pos]].provArgs, emb)
          first = false
        else:
          for pos in 0 ..< cand.len:
            argKeys[pos] = intersectKeys(argKeys[pos],
              ex.steps[emb[pos]].argKeys)
            litArgs[pos] = intersectLiterals(litArgs[pos],
              ex.steps[emb[pos]].litArgs)
            argTaints[pos] = unionKeys(argTaints[pos],
              provKeysOf(ex.steps[emb[pos]]))
            provArgs[pos] = intersectProvenance(provArgs[pos],
              translateProvArgs(ex.steps[emb[pos]].provArgs, emb))
      # Strict majority of the windowed group: a minority
      # subsequence is a detour some executions took, not the
      # procedure. (Exact clusters keep their own >=2 rule.)
      if support * 2 <= group.len:
        continue
      var steps = cand
      for pos in 0 ..< cand.len:
        steps[pos].argKeys = argKeys[pos]
        steps[pos].litArgs = litArgs[pos]
        steps[pos].provArgs = provArgs[pos]
      result.add(ConsensusCluster(skill: skills[gi], signature: sig,
        steps: steps, argTaints: argTaints, count: support))
  for i in 1 ..< result.len:
    let key = result[i]
    var j = i - 1
    while j >= 0 and before(key, result[j]):
      result[j + 1] = result[j]
      dec j
    result[j + 1] = key

proc messageWords(text: string): seq[string] =
  ## Lowercase `[a-z0-9]{3,}` runs, deduplicated, like the skill
  ## scorer's words — the guard-induction vocabulary (S13b).
  var cur = ""
  for c in text.toLower():
    if c in {'a' .. 'z', '0' .. '9'}:
      cur.add(c)
    else:
      if cur.len >= 3 and cur notin result:
        result.add(cur)
      cur = ""
  if cur.len >= 3 and cur notin result:
    result.add(cur)

proc discriminatingToken(branchMsgs, otherMsgs: seq[string]): string =
  ## S13b: the best guard token for one branch — present in at
  ## least half of its messages, absent from every message of the
  ## other selected branches. Ranked coverage desc, token asc.
  ## "" when no word discriminates (the route then goes
  ## unconditional: it is emitted as a deterministic catch-all return
  ## at its declaration position and the LLM fallback is not consulted
  ## once it is reached).
  if branchMsgs.len == 0:
    return ""
  var otherWords: seq[string] = @[]
  for m in otherMsgs:
    for w in messageWords(m):
      if w notin otherWords:
        otherWords.add(w)
  var tokens: seq[string] = @[]
  var counts: seq[int] = @[]
  for m in branchMsgs:
    for w in messageWords(m):
      var idx = -1
      for i, t in tokens:
        if t == w:
          idx = i
          break
      if idx < 0:
        tokens.add(w)
        counts.add(1)
      else:
        inc counts[idx]
  for i in 1 ..< tokens.len:
    let t = tokens[i]
    let c = counts[i]
    var j = i - 1
    while j >= 0 and (counts[j] < c or
        (counts[j] == c and tokens[j] > t)):
      tokens[j + 1] = tokens[j]
      counts[j + 1] = counts[j]
      dec j
    tokens[j + 1] = t
    counts[j + 1] = c
  for i, t in tokens:
    if 2 * counts[i] < branchMsgs.len:
      continue
    if t notin otherWords:
      return t
  ""

proc renamePlaceholders(s: string,
    keyMap: seq[tuple[oldKey, newKey: string]]): string =
  result = s
  for (o, n) in keyMap:
    result = result.replace("{{" & o & "}}", "{{" & n & "}}")

proc renameArgs(node: JsonNode,
    keyMap: seq[tuple[oldKey, newKey: string]]): JsonNode =
  case node.kind
  of JString:
    result = %renamePlaceholders(node.getStr(), keyMap)
  of JObject:
    result = newJObject()
    for k, v in node.pairs:
      result[k] = renameArgs(v, keyMap)
  of JArray:
    result = newJArray()
    for v in node:
      result.add(renameArgs(v, keyMap))
  else:
    result = node

proc branchKey(k, prefix: string): string =
  if k in ["message", "mem_text", "reply"]:
    k
  else:
    prefix & k

proc routerManifestFor*(clusters: seq[ConsensusCluster],
    executions: seq[ExecutionRecord], tasks: seq[string] = @[],
    prompts: seq[string] = @[]):
    tuple[ok: bool, manifest: JsonNode, problems: seq[string]] =
  ## S13b: induce ONE multi-branch manifest from >=2 clusters that
  ## each translate on their own: a `route` router first, then
  ## every branch's nodes renamed (`b<N>_` names, `b<N>out<K>`
  ## keys, `reply` preserved) and chained by explicit `next`
  ## ending `END`. Every cluster passed in becomes a branch, in its
  ## input (vote) order, except later tokenless branches shadowed by
  ## the first one (below); there is no fixed branch cap. Route guards
  ## are induced tokens (see `discriminatingToken`); a branch without
  ## one routes unconditional — emitted as a deterministic catch-all
  ## return at its declaration position, after the token guards, so
  ## unmatched messages take it without the LLM fallback. Only the
  ## first tokenless branch in declaration (vote) order is kept: a
  ## later tokenless branch would be shadowed by that catch-all and is
  ## dropped from the emitted routes and nodes; if fewer than 2 routes
  ## remain, induction refuses so the caller falls through. S2:
  ## token-carrying branches are declared by descending token length
  ## (stable on ties by vote order), and the first tokenless branch
  ## follows in its vote order, so
  ## the router's first-match-wins semantics prefer the more specific
  ## guard. The branch `b<N>` indices follow declaration order.
  ## Callers pass only clusters that translate on their own (see
  ## `distilledManifestFor`) and gate the result on
  ## `skillGraphProblems` before serving it.
  if clusters.len < 2:
    return (false, newJObject(), @["router induction needs at " &
      "least 2 branches, got " & $clusters.len])
  var branchManifests: seq[JsonNode] = @[]
  var branchTokens: seq[string] = @[]
  for cluster in clusters:
    let (okT, bManifest, problems) = consensusToManifest(cluster,
      tasks, prompts)
    if not okT:
      return (false, newJObject(), problems)
    branchManifests.add(bManifest)
    var branchMsgs: seq[string] = @[]
    var otherMsgs: seq[string] = @[]
    for ex in executions:
      var inSelected = false
      for bc in clusters:
        if bc.skill == ex.skill and bc.signature == ex.signature:
          inSelected = true
          break
      if not inSelected:
        continue
      if ex.signature == cluster.signature and ex.skill == cluster.skill:
        branchMsgs.add(ex.message)
      else:
        otherMsgs.add(ex.message)
    branchTokens.add(discriminatingToken(branchMsgs, otherMsgs))
  # S2: token branches first by token length desc (stable on ties:
  # vote order), then only the first tokenless branch in vote order.
  # Any later tokenless branch would be shadowed by the unconditional
  # catch-all at its declaration position, so it is dropped.
  var tokenOrder: seq[int] = @[]
  for i in 0 ..< clusters.len:
    if branchTokens[i].len > 0:
      tokenOrder.add(i)
  for i in 1 ..< tokenOrder.len:
    let idx = tokenOrder[i]
    var j = i
    while j > 0 and branchTokens[tokenOrder[j - 1]].len <
        branchTokens[idx].len:
      tokenOrder[j] = tokenOrder[j - 1]
      dec j
    tokenOrder[j] = idx
  var order = tokenOrder
  var keptTokenless = false
  for i in 0 ..< clusters.len:
    if branchTokens[i].len == 0 and not keptTokenless:
      order.add(i)
      keptTokenless = true
  if order.len < 2:
    return (false, newJObject(), @["router induction needs at " &
      "least 2 routes after dropping shadowed tokenless branches, got " &
      $order.len])
  var nodes: seq[JsonNode] = @[]
  var routes: seq[JsonNode] = @[]
  for declIdx, branchIdx in order:
    let bManifest = branchManifests[branchIdx]
    let token = branchTokens[branchIdx]
    let prefix = "b" & $(declIdx + 1)
    let bNodes = bManifest.jget("nodes")
    var keyMap: seq[tuple[oldKey, newKey: string]] = @[]
    for n in bNodes:
      let okRaw = n.jget("outKey").getStr("")
      if okRaw.len > 0 and okRaw != "reply":
        keyMap.add((okRaw, prefix & okRaw))
    var firstName = ""
    for ni in 0 ..< bNodes.len:
      let n = bNodes[ni]
      let kind = n.jget("kind").getStr()
      let newName = prefix & "_" & n.jget("name").getStr()
      if ni == 0:
        firstName = newName
      var node = newJObject()
      node["name"] = %newName
      node["kind"] = %kind
      var inKeys = newJArray()
      for k in n.jget("inKeys"):
        inKeys.add(%branchKey(k.getStr(), prefix))
      node["inKeys"] = inKeys
      let okRaw = n.jget("outKey").getStr("")
      node["outKey"] = %branchKey(okRaw, prefix)
      node["needs"] = n.jget("needs")
      if kind == "llm":
        node["prompt"] = %renamePlaceholders(
          n.jget("prompt").getStr(), keyMap)
      if kind == "tool":
        node["tool"] = n.jget("tool")
        node["args"] = renameArgs(n.jget("args"), keyMap)
      node["next"] = if ni < bNodes.len - 1:
        %(prefix & "_" & bNodes[ni + 1].jget("name").getStr())
      else:
        %"END"
      nodes.add(node)
    var route = %*{"label": prefix, "dst": firstName}
    if token.len > 0:
      route["when"] = %*{"key": "message", "op": "contains",
        "value": token}
    routes.add(route)
  var allNodes: seq[JsonNode] = @[%*{"name": "route", "kind": "router",
    "inKeys": ["message"], "outKey": "", "needs": ["llm"],
    "routes": routes}]
  allNodes.add(nodes)
  (true, %*{"name": clusters[0].skill, "abi": skillAbiVersion,
    "tasks": tasks, "nodes": allNodes}, @[])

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
  var currentMessage = ""
  var attributed = false
  var inTurn = false
  for ev in events:
    if ev.kind != JObject:
      continue
    let kind = ev.jget("type").getStr()
    if kind == "turn_start":
      current = @[]
      currentMessage = ev.jget("user_message").getStr("")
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
          let (okRec, rec0) = executionRecord(manifestName, current,
            replied = true, message = currentMessage)
          if okRec:
            var rec = rec0
            rec.message = currentMessage
            executions.add(rec)
        inTurn = false
        current = @[]
        attributed = false
      elif kind != "text":
        current.add(ev)
  # S13b first: >=2 translatable exact clusters are divergent
  # branches of one procedure — induce the router over them
  # instead of dropping every branch but the most voted. Only a
  # validator-clean induced manifest is served; anything else
  # falls through to the single-cluster flow below.
  let exactClusters = consensusClusters(executions)
  var translatable: seq[ConsensusCluster] = @[]
  for c in exactClusters:
    if consensusToManifest(c, tasks, prompts).ok:
      translatable.add(c)
  if translatable.len >= 2:
    let (routerOk, routerManifest, _) = routerManifestFor(translatable,
      executions, tasks, prompts)
    if routerOk and skillGraphProblems(routerManifest).len == 0:
      return (true, routerManifest, @[])
  var firstProblems: seq[string] = @[]
  for cluster in exactClusters:
    let (okT, manifest, problems) = consensusToManifest(cluster,
      tasks, prompts)
    if okT:
      return (true, manifest, @[])
    if firstProblems.len == 0:
      firstProblems = problems
  # S12: no exact cluster translated — try the shared
  # subsequences before giving up. Exact keeps precedence whenever
  # it translates, so alignment only ever rescues.
  for cluster in alignedClusters(executions):
    let (okT, manifest, problems) = consensusToManifest(cluster,
      tasks, prompts)
    if okT:
      return (true, manifest, @[])
    if firstProblems.len == 0:
      firstProblems = problems
  if firstProblems.len == 0:
    firstProblems = @["no consensus execution for skill '" &
      stampName & "' at body " & bodyHash]
  (false, newJObject(), firstProblems)
