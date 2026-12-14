# ocr-followups

Close the minor deferred residuals from the OCR triage closure (`odd/tasks/ocr-triage.md` L19): defense-in-depth client inventory, small correctness fixes, and lookup polish — in successive slices on the stacked branch.
Branch: `feat/ocr-followups` (off `feat/ocr-triage` tip `dfb8592`). Delivery: ask-on-risk (local work-unit commits per slice; publishing is the user's decision). Runner: `make nim-build` + `make nim-test`.

## Specs

S1 — User verbatim (2026-12-14): "vamos a meterles mano a los arreglos menores"; scope selected: "Todo lo menor junto" (defense-in-depth inventory + small correctness + import alias, successive slices). Check: this document, the branch, and the todo exist before the first write.

S2 — In scope (the deferred set from ocr-triage L19, minor/bounded part):
(a) Defense-in-depth inventory: adopt the slice-8 bounded `cappedFetch` factory in the remaining `newTlsHttpClient` users (`discord`, `telegram`, `mcp`, `mem0`, `zep`, `connect`, `otel`, `graph/hostfns` plugin fetch); `wsFrameSize` -2 consumers (`discord.nim`, `dashboard/server.nim` buffer instead of closing on oversize); legacy untagged cookies still riding http; voice recorder stderr undrained pipe.
(b) Small correctness: `catalog:80` regional catalog selection (needs `providers.nim` to retain per-endpoint `catalog_url`); `trace.nim` `writeLine` segfault on forced tracer failure (discovered in OCR slice 5).
(c) Polish: `nim/src/dashboard/live.nim` imports both `../gateway` (src) and `./gateway` (dashboard) unaliased — alias for consistency with the facade's `dashGateway` precedent (parent micro-commit at close).
Explicitly OUT of scope: mcp interactive-exchange deadline (protocol design), https within-hop rebinding (infeasible with std SNI client; mitigated in slice 8), discarded mediums/lows wholesale (S4 policy from ocr-triage), graph/skilldistill soundness root. Check: every in-scope item lands fixed+pinned or honestly refuted/deferred with evidence.

S3 — Method inherited from ocr-triage: reproduce RED before fixing (mechanism is a hypothesis); one root fix per site cluster; close against named tests; benign behavior preserved. Check: per-slice RED/GREEN evidence in the Log.

S4 — Constraints: deterministic tests in `nim/tests/` per behavior change; no new dependencies; `waku/` frozen half untouched; commit per slice on this branch. Check: suite green per slice; no `waku/` diff.

## Tasks

T1 (S2b) — Slice A small correctness: `trace.nim` writeLine nil/closed guard + `catalog:80` providers.nim surface (retain per-endpoint `catalog_url`). Route: worker F1. Status: done 2026-12-14 (commit `6cef7f2`: guarded fail-open `appendLine` seam for both write sites with caller-evidence drop-not-raise; `Endpoint.catalogUrl` retained by parser, `catalogFor` regional selection with byte-identical fallbacks pinned both sides). Commit: `6cef7f2` (see Log L2).
T2 (S2a) — Slice B client adoption: bounded factory in discord/telegram/mcp/mem0/zep/connect/otel/hostfns fetch paths. Route: worker F2. Status: pending. Commit: —
T3 (S2a) — Slice C network tails: ws -2 consumers close on oversize; legacy untagged cookies never ride http; recorder stderr drained/bounded. Route: worker F3. Status: pending. Commit: —
T4 (S2c) — Polish: alias `./gateway` in `nim/src/dashboard/live.nim`. Route: parent inline. Status: pending. Commit: —
T-final (S3,S4) — Closure: full `make nim-test` on committed tree + closure report. Route: parent. Status: pending. Commit: —

## Log

L1 (2026-12-14, user verbatim): "vamos a meterles mano a los arreglos menores" — scope confirmed by selection: "Todo lo menor junto". Preceding context: ocr-triage closed (L19 accounting) with these residuals deferred; user asked "a parte del push/PR, ¿queda algo más pendiente?" and chose to tackle the minor set now. Branch `feat/ocr-followups` created off `dfb8592`; push/PR of the whole stack remains the user's pending decision.
L2 (2026-12-14): Slice A committed as `6cef7f2` (7 files, +273/-33). Parent spot-check `make nim-build` PASS exit 0 (29s). Segfault REPRODUCED pre-fix (exit 139, SIGSEGV at `trace.nim` writeLine via turn→writeRecord on a directory-instead-of-file path) → fail-open suite green (unwritable trace, unwritable ledger, home-is-a-file, nil tracer; turnId still mints). Drop-not-raise evidence: only `app.nim:608` receipt catches; `turn`/`endTurn`/`notify` callers demonstrably do not handle tracer raises. Catalog: regional assertions failed pre-fix (global catalog selected for the China base), green post-fix; trailing-slash pairing, `base_url_env` source, no-match and bare-endpoint fallbacks pinned byte-identical. Accepted: failed trace/ledger writes drop silently by design (turn never fails); empty-endpoint divergence from Python `None` documented+pinned. RDD assess on this feature's range (base `feat/ocr-triage`, 8 paths, 336 lines): medium/`under_budget`, no review due. Next: F2 (T2 client adoption).
