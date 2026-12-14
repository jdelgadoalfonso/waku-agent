## Worker tool subset — worker-live-tools T3: the one read-only
## registry a headless worker may run tools from.
##
## The delegation single-writer rule (`delegation.nim`): only the
## orchestrator writes traces, the ledger and the database, and a
## worker never touches runtime data directly. This subset respects
## it by construction — it contains no tool that holds a db or a
## store, only tools whose effects, if any, are reads:
##
## - `search_web`, unconditionally; `fetch_url` only when the
##   supplied `settings` has `experimental` set — the same gate the
##   full registry applies (OCR GATE: a worker subset being narrower
##   never justified registering an ungated network read, least of
##   all on turns steered by untrusted content);
## - `gmail_search` and `gmail_read`, only when the caller says
##   Gmail is enabled (`settings.gmail` at every live call site).
##   They read `home/gmail-token.json`, and an access-token refresh
##   may rewrite that file — a write the user explicitly accepted
##   for workers (Log L5). `gmail_send` never registers here, in
##   either the draft or the sending form.
## - `engram_mem_search` (S19), conditionally: only when the
##   caller supplies it in `mcpTools` — the loop's already-connected
##   filtered search tool in-process, or the one filtered,
##   scrubbed-env spawn a worker subprocess makes at startup
##   (`engramSearchTools`). Registration here is by exact name:
##   no other MCP tool ever enters this subset, whatever a caller
##   hands in. Every other tool in `mcpTools` stays presence-only.
## - `self_inventory` (S16), unconditionally: the same factory the
##   full registry registers (`makeSelfInventoryTool`), bound with
##   the caller's `settings`, bundled skill dirs and an MCP-presence
##   list. It holds no db or store — it re-reads the home's skills
##   and plugins from disk, names the memory store from `settings`
##   (env keys are only ever length-checked, never returned), and
##   reads MCP presence off the supplied list by name only. Presence
##   is derived parent-side by the caller (the dashboard box's
##   already-connected registry, or an explicit empty list where
##   no connected registry exists — a worker learns it from the one filtered scrubbed spawn
##   made for it (S19)); see `buildWorkerTools`.
##
## - `list_events` (S20), unconditionally: the same factory the
##   loop registers, bound home-based (`makeListEventsToolFromHome`)
##   — local rows parsed from `home/calendar.ics`, Google merged
##   when signed in. It holds no DbConn, so a worker subprocess
##   can bind it; the loop's db-bound variant stays loop-side.
##
## - `github_read` (S21), only when the caller says the gh tool
##   is enabled (`settings.ghTool` at every live call site): the
##   same `makeGithubTool` factory and `GhRunner` seam the loop
##   binds, repo default from `settings.ghRepo`. The gh allowlist
##   verbs only — merge/comment/push are refused by the factory
##   itself, never by caller discipline.
##
## - `gitlab_read` (S22), gated exactly as the loop gates it:
##   registered when the supplied `settings` has `gitlabTool`
##   set or a token present, bound from those same settings
##   (url/token/default project) through the `gitlabGet` seam.
##   The token lives only in this process's settings snapshot —
##   never serialized into a plugin.
##
## - `browse_navigate` (S23), only when the supplied `settings`
##   has `experimental` set (loop parity): the same factory in
##   its GET-only worker variant — no forms, no POST; sessions
##   persist like the loop (user ruling 2026-12-13, the accepted
##   gmail-refresh style exception). The live single-hop fetch is
##   the default so the DNS SSRF guard runs; a recording seam rides the
##   `browseFetch` parameter in tests.
##
## The tool implementations are the exact factories `buildRegistry`
## registers (`makeSearchTool`, `makeFetchTool`, `makeGmailTools`
## in `search.nim`/`gmail.nim`): this module composes them, it
## never copies a closure, so the worker and parent tools cannot
## drift apart. Lives outside `registry.nim` so `worker_plugin`
## can import it without pulling the full registry (and its db)
## into the plugin worker, and without an import cycle.

import std/strutils

import ./calendar
import ./config
import ./github
import ./gitlab
import ./gmail
import ./google_auth
import ./search
import ./selfinventory
import ./skills
import ./tools

proc buildWorkerTools*(home: string, gmailEnabled: bool,
    searchFetch: SearchFetchFn = liveSearchFetch,
    gmailFetch: GmailHttpFn = liveGmailFetch,
    gmailNow: GmailClockFn = liveGmailNow,
    settings: Settings = Settings(),
    mcpTools: seq[Tool] = @[],
    bundled: seq[string] = bundledSkillDirs(),
    googleFetch: GoogleHttpFn = liveGoogleFetch,
    googleNow: GoogleClockFn = nil,
    ghEnabled: bool = false,
    ghRun: GhRunner = liveGhRun,
    ghRepo: string = "",
    gitlabGet: GitlabGetFn = liveGitlabGet,
    browseFetch: BrowseFetchFn = liveBrowseFetch): ToolRegistry =
  ## The worker subset, in registration order: search, fetch, then
  ## the gmail pair when enabled, then `self_inventory` (S16),
  ## then `list_events` (S20, the ICS home variant).
  ## `home` is the worker's home (the gmail token file lives under
  ## it); `gmailEnabled` is the caller's `settings.gmail` — the same
  ## opt-in the full registry gates on, never an env read at build
  ## time. The fetch seams default to the live adapters; tests
  ## inject recordings.
  ##
  ## `settings`/`mcpTools`/`bundled` ride into the one
  ## `makeSelfInventoryTool` binding, exactly as `buildRegistry`
  ## binds it in the parent: the inventory names the store from
  ## `settings` (default `Settings()` — sqlite, the safe gate for
  ## callers that loaded none), lists bundled skills from `bundled`
  ## (default `bundledSkillDirs()`, the registry's own derivation),
  ## and answers the brain line from `mcpTools` presence by name.
  ## `mcpTools` is a presence list for `self_inventory` — names
  ## only there — plus, by exact name, the one callable filtered
  ## search tool (S19): an `engram_mem_search` entry registers
  ## here and runs; every other entry is never called. Callers
  ## derive it parent-side from an already-connected registry
  ## (in-process paths), pass the subprocess's single filtered
  ## spawn (`engramSearchTools`, scrubbed env), or pass an
  ## explicit `@[]` where no connection exists.
  result.register(makeSearchTool(searchFetch))
  if settings.experimental:
    result.register(makeFetchTool(searchFetch))
  if gmailEnabled:
    for t in makeGmailTools(home, gmailFetch, false, gmailNow):
      # The read pair only, by allowlist (the S19 pattern below):
      # gmail_send is a write tool and stays out whatever the send
      # switch says — and so would any future write tool the factory
      # grew under a new name.
      if t.name in ["gmail_search", "gmail_read"]:
        result.register(t)
  if ghEnabled:
    result.register(makeGithubTool(ghRun, ghRepo))
  if settings.gitlabTool or settings.gitlabToken.strip().len > 0:
    result.register(makeGitlabTool(gitlabGet, settings.gitlabUrl,
      settings.gitlabToken, settings.gitlabProject))
  if settings.experimental:
    result.register(makeBrowseNavigateTool(browseFetch, home,
      getOnly = true))
  result.register(makeSelfInventoryTool(home, settings, mcpTools, bundled))
  result.register(makeListEventsToolFromHome(home, googleFetch, googleNow))
  # S19 allowlist, defense in depth at the registry door: even a
  # caller that hands over a broader list sees exactly the one
  # read-only search tool admitted — never a write tool, never
  # another server's tool.
  for t in mcpTools:
    if t.name == "engram_mem_search":
      result.register(t)
      break
