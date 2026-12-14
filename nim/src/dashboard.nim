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
##   binary a single file. The embed lives in `dashboard/static_embed.nim`,
##   the request handlers in `dashboard/actions.nim`, the server loop and
##   the `/api/ws` push tick in `dashboard/server.nim`, gateway supervision
##   in `dashboard/gateway.nim` and the live wiring in `dashboard/live.nim`;
##   this facade only re-exports those submodules (plus `dashboard/deps.nim`,
##   `dashboard/skills.nim` and `dashboard/status.nim`, which they build on).
import ./arena
import ./catalog
import ./dashboard/deps
import ./dashboard/static_embed
import ./dashboard/skills as dashSkills
import ./dashboard/status
import ./dashboard/actions
import ./dashboard/server
import ./dashboard/gateway as dashGateway
import ./dashboard/live

export catalog.FetchFn
## The SSE event type lives in `arena.nim` so the race pipeline shares it.
export arena.SseEmit
export deps
export static_embed
export dashSkills
export status
export actions
export server
export dashGateway
export live
