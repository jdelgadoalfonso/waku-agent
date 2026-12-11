## Worker tool subset — worker-live-tools T3: the one read-only
## registry a headless worker may run tools from.
##
## The delegation single-writer rule (`delegation.nim`): only the
## orchestrator writes traces, the ledger and the database, and a
## worker never touches runtime data directly. This subset respects
## it by construction — it contains no tool that holds a db or a
## store, only tools whose effects, if any, are reads:
##
## - `search_web` and `fetch_url`, unconditionally (fetch_url is
##   experimental-gated in the full registry; a worker's subset is
##   already the narrower surface, so the gate is not repeated);
## - `gmail_search` and `gmail_read`, only when the caller says
##   Gmail is enabled (`settings.gmail` at every live call site).
##   They read `home/gmail-token.json`, and an access-token refresh
##   may rewrite that file — a write the user explicitly accepted
##   for workers (Log L5). `gmail_send` never registers here, in
##   either the draft or the sending form.
##
## The tool implementations are the exact factories `buildRegistry`
## registers (`makeSearchTool`, `makeFetchTool`, `makeGmailTools`
## in `search.nim`/`gmail.nim`): this module composes them, it
## never copies a closure, so the worker and parent tools cannot
## drift apart. Lives outside `registry.nim` so `worker_plugin`
## can import it without pulling the full registry (and its db)
## into the plugin worker, and without an import cycle.

import ./gmail
import ./search
import ./tools

proc buildWorkerTools*(home: string, gmailEnabled: bool,
    searchFetch: SearchFetchFn = liveSearchFetch,
    gmailFetch: GmailHttpFn = liveGmailFetch,
    gmailNow: GmailClockFn = liveGmailNow): ToolRegistry =
  ## The worker subset, in registration order: search, fetch, then
  ## the gmail pair when enabled. `home` is the worker's home (the
  ## gmail token file lives under it); `gmailEnabled` is the
  ## caller's `settings.gmail` — the same opt-in the full registry
  ## gates on, never an env read at build time. The fetch seams
  ## default to the live adapters; tests inject recordings.
  result.register(makeSearchTool(searchFetch))
  result.register(makeFetchTool(searchFetch))
  if gmailEnabled:
    for t in makeGmailTools(home, gmailFetch, false, gmailNow):
      # The read pair only: gmail_send (draft or send) is a write
      # tool and stays out whatever the send switch says.
      if t.name != "gmail_send":
        result.register(t)
