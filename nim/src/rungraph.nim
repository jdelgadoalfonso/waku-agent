## `run_graph`: launch a named graph from chat, validated first.
##
## The validation lives here, not in the runner: a name must resolve
## against the runnable set the host reports (`gather` plus every
## loaded plugin graph, each with its tool/fetch verdict) before
## anything executes, `triage` is refused by name — it is the message
## router, and its full node is the very loop a chat tool runs inside
## — and a plugin whose manifest needs tool/fetch capabilities only
## launches when the experimental flag the user already opted into
## (`WAKU_EXPERIMENTAL`) is on. Both seams are nil outside the
## dashboard (CLI and arena build the registry without them), where
## the tool answers honestly that no runner is wired — the
## `save_note` remember-nil precedent.

import std/[json, sequtils, strutils]

import ./tools

type
  RunnableGraph* = tuple[name: string, needsTools: bool]
    ## One launchable graph: its canonical name (`gather`,
    ## `plugin:<name>`) and whether its manifest reaches tools or the
    ## network at run time.
  RunnableFn* = proc(): seq[RunnableGraph] {.closure.}
  GraphRunFn* = proc(name, message: string): string {.closure.}
    ## Execute a validated graph and return the honest outcome text
    ## (the draft path for gather, the plugin's reply, or why the run
    ## produced no answer).

proc launchableNames(runnable: seq[RunnableGraph]): string =
  if runnable.len == 0:
    return "(none loaded)"
  runnable.mapIt(it.name).join(", ")

proc makeRunGraphTool*(listRunnable: RunnableFn = nil,
    runGraph: GraphRunFn = nil, experimental = false): Tool =
  ## Registry wiring for `run_graph`. `experimental` is the build's
  ## `settings.experimental`, captured at registration like every
  ## other opt-in in `buildRegistry`.
  Tool(name: "run_graph",
    description: "Launch a named graph by executing it now: the " &
      "builtin `gather` morning briefing (it only drafts, never acts) " &
      "or a loaded `plugin:<name>` graph, with `message` as its input " &
      "text. Use whenever the user asks you to run, launch or execute " &
      "a graph by name. The name is validated against what is actually " &
      "installed; unknown names, `triage` (the router, not a " &
      "procedure) and tool-capable plugins without the experimental " &
      "flag are refused with the reason. Relay the result honestly, " &
      "including any draft path it names.",
    inputSchema: %*{"type": "object",
      "properties": {
        "name": {"type": "string",
          "description": "graph to launch: gather, plugin:<name>, or a bare plugin name"},
        "message": {"type": "string",
          "description": "input text for the graph (ignored by gather, which scans live sources)"}},
      "required": ["name"]},
    fn: proc(args: JsonNode): string =
      if listRunnable.isNil or runGraph.isNil:
        return "Graph execution is not available in this context " &
          "(no graph runner is wired here). From the dashboard, use " &
          "the Gather button or the `/gather` chat command; from a " &
          "terminal, `waku gather`."
      let runnable = listRunnable()
      let given = strArg(args, "name").strip()
      let message = strArg(args, "message")
      if given.len == 0:
        return "No graph name given. Launchable graphs: " &
          launchableNames(runnable) & "."
      if given == "triage":
        return "'triage' is the message router, not a launchable " &
          "graph: it already runs on every message when graph " &
          "workflows are on. To reroute one message through it, use " &
          "`/triage <message>` in the dashboard chat."
      var resolved = ""
      var needsTools = false
      for r in runnable:
        if r.name == given:
          resolved = r.name
          needsTools = r.needsTools
          break
      if resolved.len == 0 and not given.startsWith("plugin:"):
        for r in runnable:
          if r.name == "plugin:" & given:
            resolved = r.name
            needsTools = r.needsTools
            break
      if resolved.len == 0:
        return "Unknown graph '" & given & "'. Launchable graphs: " &
          launchableNames(runnable) & ". Run `self_inventory` to see " &
          "everything that is installed."
      if needsTools and not experimental:
        return "Graph '" & resolved & "' needs tool/fetch " &
          "capabilities; launching it from chat requires " &
          "WAKU_EXPERIMENTAL=1, which is off. Refusing."
      runGraph(resolved, message))
