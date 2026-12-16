## Skill graph validator — the security boundary before compilation.
##
## Validates the restricted plugin manifest subset that skills may use:
## kinds llm+router only, needs ⊆ {llm}, prompt strings, DAG reachable
## from the first node. The LLM proposes the graph; this module decides
## whether it is safe to compile.
##
## Reuses the plugin manifest schema (ABI v1) but restricts it:
## - Kinds `llm`, `router` and `tool` (S9): tool nodes are admitted
##   only for the read-only worker subset catalog (`skillToolNames`
##   below) — the same boundary `buildWorkerTools` enforces at
##   runtime. No agent/fetch kinds, no writing tools.
## - needs ⊆ {llm, tool}; routers must declare `llm`, tools `tool`.
## - llm nodes carry a `prompt` string with {{key}} placeholders.
## - Routes validated against manifest nodes; END allowed.
## - Graph must be a DAG reachable from the first node.
## - Data flow: every {{key}} in a prompt is a declared inKey, and every
##   inKey is written on EVERY path from the first node or is input state
##   (S9, must-write — a key only one converging branch writes is not
##   guaranteed to exist when the join runs). Structure alone is not
##   enough — a mistyped key must fail here, not interpolate an empty
##   string at runtime.
## - Answerability: the run must produce `reply`, the key
##   `pluginRunHeadless` answers with (S18). A graph that can never answer
##   would compile, install and then fall back to text on every turn; it is
##   refused here instead.
## - Semantic (S3): some llm prompt must read `message`, and every
##   non-empty `outKey` is `reply` or read by another node — a well-shaped
##   graph that ignores the user's message, or writes a key nobody reads,
##   is still useless. Refused last, with the node and key named; see
##   `skillGraphProblems`, which collects every semantic reason.
## - Card tags: the optional top-level `tasks` is an array of non-empty
##   strings (S1/S2) — the routing tags the skill's agent card carries, read
##   from SKILL.md frontmatter. Absent is no tasks, never an error, so a
##   skill that declares none stays always available. Nothing else at the
##   top level is read: unknown keys are dropped, exactly as before.
##
## Edge model: llm nodes flow implicitly to the next declared node;
## router nodes branch ONLY to their route destinations (no implicit
## next). This makes linear chains work naturally while keeping
## branching explicit and verifiable.

import std/json
import std/strutils
import std/tables

import ../wire  # jget

const
  skillAbiVersion* = 1
  ## Same ABI as plugins — skills compile to the same .so format.

  allowedKinds = @["llm", "router", "tool"]
  ## Skills may only declare these kinds. agent/fetch stay forbidden:
  ## parent-side effects would break worker isolation. `tool` is
  ## admitted only inside the read-only subset catalog below (S9).

  allowedNeeds = @["llm", "tool"]
  ## The only needs a skill node may declare. fetch stays forbidden.

  skillToolNames* = @["search_web", "fetch_url", "gmail_search",
    "gmail_read", "self_inventory", "engram_mem_search", "list_events",
    "github_read", "gitlab_read", "browse_navigate"]
  ## S9+S16+S19: the read-only worker subset catalog — exactly the
  ## tool names `buildWorkerTools` (`workertools.nim`) can bind in
  ## a worker scope: web search always, `fetch_url` only when the
  ## settings snapshot sets `experimental` (OCR slice 10 — the same
  ## gate the full registry applies), `self_inventory` and
  ## `list_events` always (S20, the ICS home variant),
  ## the gmail read pair when Gmail is enabled, and S19's
  ## `engram_mem_search` when a filtered search connection is
  ## supplied (in-process reuse or the subprocess's one scrubbed
  ## spawn), `github_read` when `ghEnabled` (S21, the caller's
  ## `settings.ghTool`) and `gitlab_read` when the settings
  ## snapshot enables GitLab (S22) and `browse_navigate` when
  ## it sets `experimental` (S23, GET-only variant). A drift
  ## pin in
  ## `test_skillgraph` keeps the two lists equal; the runtime subset
  ## remains the real boundary, this list is the compile-time mirror
  ## so a manifest naming a still-loop-only tool (`list_events`,
  ## `run_graph`, …) is refused here with its reason.

  intOps = @["len_gt", "len_lt"]
  ## Condition operators whose value must be an integer.

  strOps = @["eq", "contains"]
  ## Condition operators whose value must be a string.

  inputStateKeys = @["message", "mem_text"]
  ## State keys every skill run provides, so a node may read them without
  ## an earlier node writing them.

type
  SkillGraphError* = object of CatchableError
    ## Raised when a skill graph fails validation.

  SkillRoute* = object
    ## One validated route. `hasWhen` false means the route carries no
    ## condition: it emits an unconditional return at its declaration
    ## position (a deterministic catch-all for induced routers, where
    ## tokenless branches are declared last), never the LLM fallback.
    label*: string
    dst*: string
    hasWhen*: bool
    condKey*: string
    condOp*: string
    condInt*: int
    condStr*: string

  SkillNode* = object
    name*: string
    kind*: string
    inKeys*: seq[string]
    outKey*: string
    needs*: seq[string]
    prompt*: string
    next*: string
      ## S13a: explicit successor node name (or "END") for llm/tool
      ## nodes after the first router; "" = none declared. Routers
      ## refuse it — their routes are their edges.
    tool*: string
      ## S9: the catalog tool name (kind `tool` only; "" otherwise).
    args*: JsonNode
      ## S9: the tool argument template object (kind `tool` only);
      ## string leaves may carry {{key}} placeholders over inKeys.
    routes*: seq[SkillRoute]

  SkillGraph* = object
    name*: string
    tasks*: seq[string]
      ## The skill's optional routing tags (S1/S2), declared as `tasks:` in
      ## SKILL.md frontmatter and carried into the manifest. Empty means
      ## "no tags": the card is always listed, never filtered out.
    nodes*: seq[SkillNode]

proc validSlugComponent(name: string): bool =
  ## One component that is safe as a filesystem stem (`<name>.so`,
  ## `<name>.nim`, plugin lock/marker files) and as generated-code
  ## text: a leading lowercase letter or digit, then lowercase
  ## letters, digits, `-` or `_`. This is the repo's skill-slug rule
  ## (`memory_admin`'s slugPattern for authored skills) widened only
  ## where existing graphs already live: `_` (node names like
  ## `b1_first`) and a single-character name (`x` in the cache
  ## tests). It rejects separators, dots (so `..` and `a/../b`),
  ## quotes, spaces and CR/LF by construction — the GRAPH cluster
  ## (OCR slice 1) flowed raw names into paths and generated Nim.
  if name.len == 0:
    return false
  if name[0] notin {'a'..'z', '0'..'9'}:
    return false
  for c in name:
    if c notin {'a'..'z', '0'..'9', '-', '_'}:
      return false
  true

proc strSeq(node: JsonNode, key: string): seq[string] =
  ## A string array, or @[] when absent. Non-string entries fail.
  let arr = node.jget(key)
  if arr.kind == JNull:
    return @[]
  if arr.kind != JArray:
    raise newException(SkillGraphError,
      "skill graph key '" & key & "' must be an array of strings")
  for item in items(arr):
    if item.kind != JString:
      raise newException(SkillGraphError,
        "skill graph key '" & key & "' must be an array of strings")
    result.add(item.getStr())

proc taskTags(manifest: JsonNode): seq[string] =
  ## The optional top-level `tasks`: an array of non-empty strings (S1/S2).
  ## Stricter than `strSeq` on purpose — an empty tag matches nothing, so a
  ## card carrying one would silently never be picked. An absent key (or an
  ## empty array) is no tasks, which is the always-listed default.
  let arr = manifest.jget("tasks")
  if arr.kind == JNull:
    return @[]
  if arr.kind != JArray:
    raise newException(SkillGraphError,
      "skill graph key 'tasks' must be an array of non-empty strings")
  for item in items(arr):
    if item.kind != JString or item.getStr().strip().len == 0:
      raise newException(SkillGraphError,
        "skill graph key 'tasks' must be an array of non-empty strings")
    result.add(item.getStr())

proc parseWhen(item: JsonNode, nodeName, label: string): SkillRoute =
  ## Validate the optional `when` condition of one route: an object
  ## {key, op, value} with op in the closed catalog and the value type
  ## the op demands. Absent `when` leaves hasWhen false. `contains`
  ## matches case-insensitively at generation (both sides lowered),
  ## so induced lowercase tokens hit any-case messages; eq/len stay
  ## exact.
  let w = item.jget("when")
  if w.kind == JNull:
    return
  if w.kind != JObject:
    raise newException(SkillGraphError,
      "skill graph node '" & nodeName & "': route '" & label &
      "' when must be an object with key, op and value")
  let key = w.jget("key")
  if key.kind != JString or key.getStr().len == 0:
    raise newException(SkillGraphError,
      "skill graph node '" & nodeName & "': route '" & label &
      "' when needs a non-empty key string")
  let op = w.jget("op")
  if op.kind != JString or
      (op.getStr() notin intOps and op.getStr() notin strOps):
    raise newException(SkillGraphError,
      "skill graph node '" & nodeName & "': route '" & label &
      "' when op must be one of len_gt, len_lt, eq, contains")
  let value = w.jget("value")
  result.hasWhen = true
  result.condKey = key.getStr()
  result.condOp = op.getStr()
  if op.getStr() in intOps:
    if value.kind != JInt:
      raise newException(SkillGraphError,
        "skill graph node '" & nodeName & "': route '" & label &
        "' when op '" & op.getStr() & "' needs an integer value")
    result.condInt = value.getInt()
  else:
    if value.kind != JString:
      raise newException(SkillGraphError,
        "skill graph node '" & nodeName & "': route '" & label &
        "' when op '" & op.getStr() & "' needs a string value")
    result.condStr = value.getStr()

proc parseRoutes(def: JsonNode, nodeName: string,
                 nodeNames: seq[string]): seq[SkillRoute] =
  ## Validate routes: array of {label, dst, when?}, labels unique,
  ## dst ∈ {END, manifest nodes}, conditions from the closed catalog.
  ## A no-`when` route is an unconditional return at its declaration
  ## position, so at most one is allowed and it must be last.
  let arr = def.jget("routes")
  if arr.kind == JNull or arr.kind != JArray or arr.len == 0:
    raise newException(SkillGraphError,
      "skill graph node '" & nodeName & "': router needs a non-empty routes array")
  for item in items(arr):
    if item.kind != JObject:
      raise newException(SkillGraphError,
        "skill graph node '" & nodeName & "': every route must be an object with label and dst")
    let label = item.jget("label")
    let dst = item.jget("dst")
    if label.kind != JString or label.getStr().len == 0:
      raise newException(SkillGraphError,
        "skill graph node '" & nodeName & "': every route needs a non-empty label string")
    if dst.kind != JString or dst.getStr().len == 0:
      raise newException(SkillGraphError,
        "skill graph node '" & nodeName & "': route '" & label.getStr() & "' needs a non-empty dst string")
    if dst.getStr() != "END" and dst.getStr() notin nodeNames:
      raise newException(SkillGraphError,
        "skill graph node '" & nodeName & "': route '" & label.getStr() & "' names unknown node '" & dst.getStr() & "'")
    for seen in result:
      if seen.label == label.getStr():
        raise newException(SkillGraphError,
          "skill graph node '" & nodeName & "': duplicate route label '" & label.getStr() & "'")
    var route = parseWhen(item, nodeName, label.getStr())
    route.label = label.getStr()
    route.dst = dst.getStr()
    result.add(route)
  # A no-`when` route returns unconditionally where it is declared, so
  # every route after it would be shadowed. Keep first-match-wins honest
  # with the validator: at most one unconditional route, and only last.
  var noWhenLabels: seq[string] = @[]
  for r in result:
    if not r.hasWhen:
      noWhenLabels.add(r.label)
  if noWhenLabels.len > 1:
    raise newException(SkillGraphError,
      "skill graph node '" & nodeName & "': routes '" &
      noWhenLabels.join("', '") &
      "' without when; only the last route may omit when")
  if noWhenLabels.len == 1 and result[^1].hasWhen:
    raise newException(SkillGraphError,
      "skill graph node '" & nodeName & "': route '" & noWhenLabels[0] &
      "' without when must be the last route")

proc buildAdjacency(nodes: seq[SkillNode]): Table[string, seq[string]] =
  ## The one edge model, shared with `buildPluginGraph` (S13a):
  ## before the first router, nodes chain sequentially (llm/tool →
  ## next declared node); a router edges to its route destinations
  ## only; after the first router, a node edges ONLY to its
  ## declared `next` (`END`/absent = terminal) — that is what lets
  ## a routed branch be multi-step instead of stopping after its
  ## first node.
  for n in nodes:
    result[n.name] = @[]
  var seenRouter = false
  for i, n in nodes:
    if n.kind == "router":
      seenRouter = true
      for r in n.routes:
        if r.dst != "END":
          result[n.name].add(r.dst)
    elif seenRouter:
      if n.next.len > 0 and n.next != "END":
        result[n.name].add(n.next)
    elif i < nodes.len - 1:
      result[n.name].add(nodes[i + 1].name)

proc promptPlaceholders(prompt: string): seq[string] =
  ## Closed `{{key}}` placeholders in a prompt, in order of appearance,
  ## without duplicates. An unclosed `{{` is not a placeholder any
  ## interpolation step would fill, so it is left alone.
  var i = 0
  while true:
    let open = prompt.find("{{", i)
    if open < 0:
      break
    let close = prompt.find("}}", open + 2)
    if close < 0:
      break
    let key = prompt[open + 2 ..< close]
    if key notin result:
      result.add(key)
    i = close + 2

proc argPlaceholders(node: JsonNode): seq[string] =
  ## Every {{key}} placeholder in any string leaf of a tool args
  ## template, in order, without duplicates (S9) — nested objects and
  ## arrays included, since a tool's arguments nest freely.
  if node.kind == JString:
    for key in promptPlaceholders(node.getStr()):
      if key notin result:
        result.add(key)
  elif node.kind == JObject:
    for _, v in node.pairs:
      for key in argPlaceholders(v):
        if key notin result:
          result.add(key)
  elif node.kind == JArray:
    for v in items(node):
      for key in argPlaceholders(v):
        if key notin result:
          result.add(key)

proc checkDataFlow(nodes: seq[SkillNode]) =
  ## S9: keys must actually flow. Every declared inKey needs a writer
  ## that runs on EVERY path from the first node to this one (must-
  ## write), or input state — and every prompt placeholder must be
  ## declared. Reading a key from a sibling branch is rejected: that
  ## branch may never run, so the value is not guaranteed to exist
  ## when this node runs. The old may-write union (a producer
  ## upstream on ANY path) accepted exactly that at a join; the
  ## intersection over predecessors is the fix.
  let adj = buildAdjacency(nodes)

  var preds: Table[string, seq[string]]
  var byName: Table[string, SkillNode]
  for n in nodes:
    preds[n.name] = @[]
    byName[n.name] = n
  for n in nodes:
    for dst in adj[n.name]:
      preds[dst].add(n.name)

  # Topological order (sources first) via post-order DFS reversed.
  # checkDag runs before this and rejects cycles/unreachable nodes,
  # so every node is visited from the first.
  var order: seq[string] = @[]
  var mark: Table[string, int]
  proc visit(name: string) =
    if mark.getOrDefault(name, 0) != 0:
      return
    mark[name] = 1
    for dst in adj[name]:
      visit(dst)
    mark[name] = 2
    order.add(name)
  visit(nodes[0].name)
  for i in 0 ..< order.len div 2:
    swap(order[i], order[order.high - i])

  # `available[name]` = keys a strictly upstream node writes on every
  # path to `name`; `written[name]` adds the node's own outKey.
  var available: Table[string, seq[string]]
  var written: Table[string, seq[string]]
  for name in order:
    var avail: seq[string]
    if name == nodes[0].name:
      avail = inputStateKeys
    else:
      var firstPred = true
      for p in preds[name]:
        if firstPred:
          avail = written[p]
          firstPred = false
        else:
          var both: seq[string] = @[]
          for k in avail:
            if k in written[p] and k notin both:
              both.add(k)
          avail = both
    available[name] = avail
    written[name] = avail
    let outKey = byName[name].outKey
    if outKey.len > 0 and outKey notin written[name]:
      written[name].add(outKey)

  for n in nodes:
    if n.kind == "llm":
      for key in promptPlaceholders(n.prompt):
        if key notin n.inKeys:
          raise newException(SkillGraphError,
            "skill graph node '" & n.name & "': prompt placeholder '{{" &
            key & "}}' is not one of its inKeys")
    if n.kind == "tool":
      for key in argPlaceholders(n.args):
        if key notin n.inKeys:
          raise newException(SkillGraphError,
            "skill graph node '" & n.name & "': args placeholder '{{" &
            key & "}}' is not one of its inKeys")
    for key in n.inKeys:
      if key in available[n.name]:
        continue
      raise newException(SkillGraphError,
        "skill graph node '" & n.name & "': inKey '" & key &
        "' is neither produced by an earlier node on every path nor " &
        "an input state key")

proc checkCanAnswer(nodes: seq[SkillNode]) =
  ## S18: the run must have a way to answer. `pluginRunHeadless` answers
  ## `state["reply"]`, and the generator writes that key in exactly two
  ## shapes: for the LAST declared node when it is an llm node, and for any
  ## llm node that declares `outKey: "reply"` itself. A graph whose last
  ## declared node is a router writes neither, so the skill would validate,
  ## compile, install and answer nothing on every turn — the loop would
  ## silently fall back to text forever. Refuse it at the boundary instead.
  let last = nodes[^1]
  if last.kind == "llm":
    return
  for n in nodes:
    # S9: a tool node writing `reply` answers the run the same way an
    # llm node does — `pluginRunHeadless` reads state["reply"],
    # whoever wrote it.
    if n.outKey == "reply":
      return
  raise newException(SkillGraphError,
    "skill graph last declared node '" & last.name & "' is a router and no llm " &
    "node declares outKey \"reply\", so the compiled skill would answer " &
    "nothing: end the graph with an llm node or give an llm node outKey \"reply\"")

proc checkDag(nodes: seq[SkillNode]) =
  ## Verify the graph is a DAG reachable from the first node, using the
  ## shared edge model (see buildAdjacency).
  let adj = buildAdjacency(nodes)

  # DFS from first node, detect cycles and collect reachable
  var visited: Table[string, bool]  # false = in stack, true = done
  var reachable: seq[string]

  proc dfs(name: string) =
    if name in visited:
      if not visited[name]:
        raise newException(SkillGraphError,
          "skill graph has a cycle at node '" & name & "'")
      return
    visited[name] = false
    reachable.add(name)
    for dst in adj[name]:
      dfs(dst)
    visited[name] = true

  dfs(nodes[0].name)

  # Every node must be reachable
  for n in nodes:
    if n.name notin reachable:
      raise newException(SkillGraphError,
        "skill graph node '" & n.name & "' is unreachable from the first node")

proc semanticProblems(nodes: seq[SkillNode]): seq[string] =
  ## S3: the closed-vocab semantic rules, checked only once the graph
  ## is structurally sound. Every applicable reason is collected, in a
  ## fixed order — the message rule first, then dead outKeys in
  ## declaration order — so a caller feeding the reasons back (a
  ## bounded redraft) sees all of them at once, not one per round.
  var readsMessage = false
  for n in nodes:
    if n.kind == "llm" and "message" in promptPlaceholders(n.prompt):
      readsMessage = true
    if n.kind == "tool" and "message" in argPlaceholders(n.args):
      readsMessage = true
  if not readsMessage:
    result.add("skill graph must read 'message': no llm prompt or " &
      "tool args contain {{message}}")
  for i, n in nodes:
    if n.outKey.len == 0 or n.outKey == "reply":
      continue
    var read = false
    for j, other in nodes:
      if j != i and n.outKey in other.inKeys:
        read = true
    if not read:
      result.add("skill graph node '" & n.name & "': outKey '" & n.outKey &
        "' is neither 'reply' nor read by any other node")

proc parseCheckedGraph(manifest: JsonNode): SkillGraph =
  ## Parse a manifest and run every structural/existing check (shape,
  ## DAG, data flow, answerability). Raises SkillGraphError with the
  ## first violation. The semantic rules (S3) are deliberately not
  ## here: `skillGraphProblems` needs the parsed graph back even when
  ## a semantic reason applies, and `validateSkillGraph` layers the
  ## semantic raise-first on top of this.
  if manifest.kind != JObject:
    raise newException(SkillGraphError, "skill graph manifest must be a JSON object")

  let name = manifest.jget("name")
  if name.kind != JString or name.getStr().len == 0:
    raise newException(SkillGraphError, "skill graph needs a non-empty name")
  if not validSlugComponent(name.getStr()):
    raise newException(SkillGraphError,
      "skill graph name must be a slug like 'weekly-review': lowercase " &
      "letters, digits, '-' or '_', starting with a letter or digit")

  let abi = manifest.jget("abi")
  if abi.kind != JInt or abi.getInt() != skillAbiVersion:
    raise newException(SkillGraphError,
      "skill graph abi must be " & $skillAbiVersion)

  let tasks = taskTags(manifest)

  let defs = manifest.jget("nodes")
  if defs.kind != JArray or defs.len == 0:
    raise newException(SkillGraphError, "skill graph needs a non-empty nodes array")

  # First pass: collect all node names (routes may reference later nodes)
  var nodeNames: seq[string] = @[]
  for def in items(defs):
    if def.kind != JObject:
      raise newException(SkillGraphError, "skill graph node must be a JSON object")
    let n = def.jget("name")
    if n.kind != JString or n.getStr().len == 0:
      raise newException(SkillGraphError, "skill graph node needs a non-empty name")
    if not validSlugComponent(n.getStr()):
      raise newException(SkillGraphError,
        "skill graph node name must be a slug like 'summarize': lowercase " &
        "letters, digits, '-' or '_', starting with a letter or digit")
    if n.getStr() in nodeNames:
      raise newException(SkillGraphError,
        "skill graph has duplicate node name '" & n.getStr() & "'")
    nodeNames.add(n.getStr())

  # Second pass: parse and validate each node
  var nodes: seq[SkillNode] = @[]
  for def in items(defs):
    let n = def.jget("name").getStr()
    let k = def.jget("kind")
    if k.kind != JString or k.getStr() notin allowedKinds:
      raise newException(SkillGraphError,
        "skill graph node '" & n & "' has forbidden kind '" &
        k.getStr("") & "' (only llm, router and tool allowed)")

    let needs = strSeq(def, "needs")
    for need in needs:
      if need notin allowedNeeds:
        raise newException(SkillGraphError,
          "skill graph node '" & n & "' has forbidden need '" & need & "'")
    if k.getStr() == "router" and "llm" notin needs:
      raise newException(SkillGraphError,
        "skill graph router '" & n &
        "' must declare needs [\"llm\"]: its fallback route decision is an LLM call")
    # S9 kind/need correspondence: a need declares the host capability
    # the generated code will actually call. An llm node declaring
    # "tool" (or a tool node declaring "llm") would enable a
    # capability its branch never uses — refuse the lie.
    if k.getStr() == "llm" and "tool" in needs:
      raise newException(SkillGraphError,
        "skill graph llm node '" & n &
        "' must not declare need \"tool\": llm nodes make no tool calls")
    if k.getStr() == "tool" and "llm" in needs:
      raise newException(SkillGraphError,
        "skill graph tool node '" & n &
        "' must not declare need \"llm\": tool nodes make no llm calls")

    var prompt = ""
    if k.getStr() == "llm":
      let p = def.jget("prompt")
      if p.kind != JString:
        raise newException(SkillGraphError,
          "skill graph llm node '" & n & "' needs a string prompt")
      prompt = p.getStr()

    var routes: seq[SkillRoute] = @[]
    if k.getStr() == "router":
      routes = parseRoutes(def, n, nodeNames)

    var toolName = ""
    var toolArgs = newJObject()
    if k.getStr() == "tool":
      let tn = def.jget("tool")
      if tn.kind != JString or tn.getStr().len == 0:
        raise newException(SkillGraphError,
          "skill graph tool node '" & n &
          "' needs a non-empty 'tool' name")
      toolName = tn.getStr()
      if toolName notin skillToolNames:
        raise newException(SkillGraphError,
          "skill graph tool node '" & n & "': tool '" & toolName &
          "' is not in the worker subset catalog (" &
          skillToolNames.join(", ") & ")")
      if "tool" notin needs:
        raise newException(SkillGraphError,
          "skill graph tool node '" & n &
          "' must declare needs [\"tool\"]: its call is a host toolCall")
      let a = def.jget("args")
      if a.kind == JObject:
        toolArgs = a
      elif a.kind != JNull:
        raise newException(SkillGraphError,
          "skill graph tool node '" & n & "' args must be an object")
      if def.jget("outKey").getStr("").len == 0:
        raise newException(SkillGraphError,
          "skill graph tool node '" & n &
          "' must declare an outKey: its result has to land somewhere")

    # S13a: explicit successor for post-router branch nodes. The
    # name must resolve now that every node name is known; END is
    # the terminal spelling. A router declaring `next` would lie
    # about its edges (routes already are them), so it is refused.
    var nextNode = ""
    let nx = def.jget("next")
    if nx.kind == JString:
      nextNode = nx.getStr()
      if nextNode.len == 0:
        raise newException(SkillGraphError,
          "skill graph node '" & n &
          "': 'next' must be a non-empty node name or \"END\"")
      if k.getStr() == "router":
        raise newException(SkillGraphError,
          "skill graph router '" & n &
          "' must not declare 'next': its routes are its edges")
      if nextNode != "END" and nextNode notin nodeNames:
        raise newException(SkillGraphError,
          "skill graph node '" & n & "': 'next' names unknown node '" &
          nextNode & "'")
    elif nx.kind != JNull:
      raise newException(SkillGraphError,
        "skill graph node '" & n &
        "': 'next' must be a string node name or \"END\"")

    nodes.add(SkillNode(
      name: n,
      kind: k.getStr(),
      inKeys: strSeq(def, "inKeys"),
      outKey: def.jget("outKey").getStr(""),
      needs: needs,
      prompt: prompt,
      next: nextNode,
      tool: toolName,
      args: toolArgs,
      routes: routes
    ))

  checkDag(nodes)
  checkDataFlow(nodes)
  checkCanAnswer(nodes)

  result = SkillGraph(name: name.getStr(), tasks: tasks, nodes: nodes)

proc validateSkillGraph*(manifest: JsonNode): SkillGraph =
  ## Validate a skill graph manifest. Raises SkillGraphError on any
  ## violation. Returns the parsed graph on success. The semantic
  ## rules (S3) run last and raise only their first reason, so every
  ## pre-existing error string is unchanged for graphs that already
  ## failed — callers that want all of them use `skillGraphProblems`.
  let graph = parseCheckedGraph(manifest)
  let problems = semanticProblems(graph.nodes)
  if problems.len > 0:
    raise newException(SkillGraphError, problems[0])
  result = graph

proc skillGraphProblems*(manifest: JsonNode): seq[string] =
  ## Every reason `validateSkillGraph` would refuse this manifest, as
  ## named strings: @[] when it validates. A structural/existing
  ## failure reports that single error (the validator raises only the
  ## first); a structurally sound graph reports ALL semantic reasons
  ## (S3) — feeding a redraft needs the whole list, not one per round.
  try:
    let graph = parseCheckedGraph(manifest)
    return semanticProblems(graph.nodes)
  except SkillGraphError as e:
    return @[e.msg]
