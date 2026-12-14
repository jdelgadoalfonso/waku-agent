# dashboard-module-split

Split `nim/src/dashboard.nim` (5,271 lines at baseline, 166 proc declarations, 136 exported declarations / 134 unique, 30 types, 44-field `DashboardDeps`, 186 unique exported symbols) into `nim/src/dashboard/` submodules, behavior-preserving, with `dashboard.nim` as a re-exporting facade.
Branch: `feat/dashboard-module-split` (off `feat/logitration-skill-draft` @ `894beda`). Delivery: ask-on-risk (local work-unit commits only; publishing is the user's decision). Runner: `make nim-build` + `make nim-test` (parallel suite, ~3m40s observed 2026-12-13).

## Specs

S1 — Resume the agreed refactor. User verbatim (2026-12-13): "lo dejamos así, mañana retomamos el refactor de dashboard.nim y los hallazgos de ocr". Resumed (2026-12-14) with selection: "Split de dashboard.nim". Check: this document, the branch, and the todo exist before the first source write.

S2 — Target layout (proposal, accepted): `nim/src/dashboard/{deps,static_embed,skills,status,actions,server,gateway,live}.nim`; `dashboard.nim` stays as a facade re-exporting every exported symbol (baseline: 186 unique symbols, must stay identical) so the 14 test files directly importing `dashboard` (36 files mention it) pass unchanged; `nim/src/waku.nim` (only src importer) unchanged. Check: `make nim-build` green; `make nim-test` green.

S3 — Dependency DAG (proposal, accepted): `deps <- {static_embed, skills, status} <- actions <- server <- gateway <- live <- dashboard facade <- waku.nim`. Banner-section inventory (2026-12-13 proposal): L492 embed, L1902 POST/SSE, L3212 server loop, L3568 live wiring, L4326 gateway supervision — hints only, re-locate after each move. Move-only commits; per phase `make nim-build` + tests; full `make nim-test` at slice end. Check: build/test evidence recorded per slice.

S4 — Non-goals (constraints): do not regroup `DashboardDeps` fields (tests construct them); no route/payload changes; no new dependencies. Check: `DashboardDeps` field names/order unchanged in the diff; no new imports beyond stdlib/existing deps.

S5 — Known pitfalls: `staticCheckoutDir` derives from `currentSourcePath()` with two `../` levels (nim/src/ -> repo root `data/static`); moving into `nim/src/dashboard/` needs one more `../`. `test_embed` pins the asset count. Check: `test_embed` green.

S6 — Docs in the same change (AGENTS.md rule 9): update `nim/README.md` (proposal inventory: lines 25, 256, 266) and any other stale claims the split falsifies. Check: docs match the new layout.

## Tasks

T1 (S1-S3) — Phase 0 baseline: symbol inventory (procs/types/exported) + green `make nim-test` on the untouched tree. Route: worker W1. Status: done 2026-12-14 (inventory: 166 proc decls, 136 exported decls / 134 unique, 30 types, 44 `DashboardDeps` fields, 186 unique exported symbols; baseline `make nim-test` PASS exit 0). Commit: slice-1 refactor commit (see Log L4).
T2 (S2-S5) — Extract `deps.nim`: shared seam types, `WakuBox`, `DashboardDeps` (fields untouched); facade re-export keeps every symbol reachable. Route: worker W1. Status: done 2026-12-14 (first type block, 187 lines, moved verbatim into `nim/src/dashboard/deps.nim`; `dashboard.nim` +2 lines `import ./dashboard/deps` / `export deps`; section-local types — `Slash*`, `Gateway*`, `LoopStepFn`/`MultiplexSeams` — stay in `dashboard.nim` for their slices; exported set 186 = 186, static parity check; `DashboardDeps` 44 fields identical). Commit: slice-1 refactor commit (see Log L4).
T3 (S2,S3,S5) — Extract `static_embed.nim` (fix `staticCheckoutDir` depth; keep `test_embed` green). Route: worker W2. Status: done 2026-12-14 (`dashboard/static_embed.nim`, 144 lines: embed section verbatim + `staticTypes`/`contentTypeFor`; `staticCheckoutDir` gained the third `../`; `test_embed` green in the full suite). Commit: slice-2 refactor commit (see Log L6).
T4 (S2,S3) — Extract `skills.nim`. Route: worker W2. Status: done 2026-12-14 (`dashboard/skills.nim`, 647 lines: `validSkillDoc`..`forkBundledSkill` verbatim incl. `ForkSkillResult` and draft-prompt consts; facade imports it as `dashSkills` because `src/skills.nim` owns the basename). Commit: slice-2 refactor commit (see Log L6).
T5 (S2,S3) — Extract `status.nim`. Route: worker W2. Status: done 2026-12-14 (`dashboard/status.nim`, 1087 lines: `tracePath`..`statusPayload` verbatim incl. `skillRows`/`skillStatusesFor` as status sections). Commit: slice-2 refactor commit (see Log L6).
T6 (S2,S3) — Extract `actions.nim`. Route: worker W3. Status: pending. Commit: —
T7 (S2,S3) — Extract `server.nim`. Route: worker W3. Status: pending. Commit: —
T8 (S2,S3) — Extract `gateway.nim`. Route: worker W4. Status: pending. Commit: —
T9 (S2,S3) — Extract `live.nim`. Route: worker W4. Status: pending. Commit: —
T10 (S6,S3) — Docs (`nim/README.md` + stale claims) + final full `make nim-test`. Route: worker W5. Status: pending. Commit: —

Slice plan (5 move-only commits; the parent commits after each worker returns):
- Slice 1 (W1): T1+T2 — deps foundation.
- Slice 2 (W2): T3+T4+T5 — leaf modules.
- Slice 3 (W3): T6+T7 — actions+server.
- Slice 4 (W4): T8+T9 — gateway+live.
- Slice 5 (W5): T10 — docs; final full suite.

## Log

L1 (2026-12-13, user verbatim): "lo dejamos así, mañana retomamos el refactor de dashboard.nim y los hallazgos de ocr". Split proposal recorded in Engram topic `dashboard-nim-module-split-proposal`; OCR report at `output/nim-scan.json` (untracked). OCR triage stays queued after this feature.
L2 (2026-12-14): user resumed: "Split de dashboard.nim". Branch `feat/dashboard-module-split` created off `894beda`. Execution grouped into 5 reviewable slices (see Tasks); one worker per slice, workers do not commit (the parent commits move-only slices); per-worker gates: `make nim-build` + full `make nim-test` (3m40s < 5-min threshold, so full suite per slice is proportionate).
L3 (2026-12-14): Slice 1 (W1) returned `completed`, covering S1-S5 (S6 pending T10). Evidence: baseline `make nim-test` PASS exit 0 (untouched tree); after move `make nim-build` PASS + `make nim-test` PASS exit 0 with `waku.nim` and all tests untouched; parent spot-check re-ran `make nim-build` PASS exit 0 (25s). Count corrections vs the 2026-12-13 proposal: 30 type declarations (not 31); 136 exported proc declarations = 134 unique (`sessionAction`/`embedPage` forward-declared + defined); 14 test files directly import `dashboard` (36 mention it); 186 unique exported symbols = 134 procs + 30 types + 20 consts + 2 re-exports. `deps.nim` reaches `Settings`/`Waku`/`LlmClient` via `../app`, mirroring `dashboard.nim`'s own route — kept for move-only. Next: commit slice 1, RDD assess, launch W2 (T3-T5).
L4 (2026-12-14): Slice 1 committed as `a680926` `refactor(dashboard): extract shared seam types into dashboard/deps` (2 files, +211/-−188 incl. `deps.nim` header/imports; moved body verbatim). RDD assess (baseRef `feat/logitration-skill-draft`, committedOnly): risk medium, `reviewDue` false (`under_budget`), candidate not consumed, writer profile large/runtime; plan: writer self-verification stands, no independent verifier, no native review due; the reviewed boundary stays pending at `894beda` for the accumulated slice. Next: W2 (T3 static_embed incl. `staticCheckoutDir` depth fix, T4 skills, T5 status).
L5 (2026-12-14): Slice 2 (W2) returned `completed`, covering S2-S5. Evidence: `make nim-build` PASS exit 0 (no warnings) + `make nim-test` PASS exit 0 incl. `test_embed`; parent spot-check re-ran `make nim-build` PASS exit 0 (28s). Move-only verified line-for-line vs HEAD (only intentional diff: the two `staticCheckoutDir` depth lines). Boundary calls accepted by the parent: `jsonStr`/`jsonBool` homed in `deps.nim` (DAG root; leaf `skills` needs them and no lower home exists) with a header note; `staticTypes`/`contentTypeFor` with `static_embed`; `dashSkills` facade alias; 13 compiler-flagged unused facade imports dropped. Exported-set parity exact (0 missing/0 added); the absolute type count differs by counting method (30 in slice 1 vs 31 by W2's parser) — set identity holds either way. Next: commit slice 2, RDD assess over the accumulated range, launch W3 (T6 actions + T7 server).
L6 (2026-12-14): Slice 2 committed as `585f8c9` (5 files, +1904/-1806 incl. the three new submodules; moved bodies verbatim except the `staticCheckoutDir` depth lines). RDD assess over the accumulated range (baseRef `feat/logitration-skill-draft`, committedOnly; 6 paths, 4152 changed lines): risk medium, `reviewDue` false (`under_budget`), candidate not consumed; writer self-verification stands, no independent verifier, no native review due; the boundary stays pending at `894beda`. Next: W3 (T6 actions + T7 server — the largest remaining groups).