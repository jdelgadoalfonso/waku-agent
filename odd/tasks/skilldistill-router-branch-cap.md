# skilldistill-router-branch-cap

Router branch cap removal (S13b residual): every translatable cluster becomes a branch; there is no fixed top-4 limit.
Branch: `main` (own repo). Runner: `make nim-build` + `make nim-test`; OCR review of the diff before commit (user pattern 2026-12-16).

## Specs

S1 — User verbatim (2026-12-16): "acabo de hacer el push, vamos con el siguiente slice de la lista"; scope selected: "Sin cap fijo (recomendado)" — "Todas las ramas translatables entran en orden de votos; el gate sigue siendo translatables + validador. El tamaño lo marca la ventana de ejecuciones, no un ordinal mágico." Preceding: word-boundary `c68ffc1` and token ordering `fb9c46e` landed with the top-4 cap explicitly OUT; the cap is an induction-local `min(4, clusters.len)` with no validator branch/node limit behind it (verified 2026-12-16). Check: this document, its Engram mirror, and the todo exist before the first write.

S2 — In scope: in `routerManifestFor` (`nim/src/graph/skilldistill.nim`), remove the top-4 slice: `branches` is every cluster passed in (callers already gate on clusters that translate on their own, and the result stays gated on `skillGraphProblems`). Vote order remains the input order; the token-length declaration ordering from the previous slice applies over all branches unchanged. Generated code and template version are untouched (route count lives in the manifest, so cache keys change naturally). Check: five translatable branches all appear as routes (the previous "capped at the top 4" pin inverts to "every translatable branch is present"); a fifth-by-votes branch holding the longest token is still declared first (ordering composes with cap removal); existing router-induction outcomes for <=4 branches are unchanged.
Explicitly OUT (named residuals, never silently claimed fixed): unconditional-route opacity, dynamic best-match runtime selection, vote ranking itself, branch-count performance bounds beyond the existing execution window. Check: residuals stay named in Log.

S3 — Constraints: RED-first per rule; deterministic tests in `nim/tests`; no new dependencies; `waku/` untouched; OCR diff review before commit, commit after OCR fixes per the user's standing pattern, push by the user. Check: full `make nim-test` green at closure.

## Tasks

T1 (S2) — RED pins: fifth translatable branch present; fifth-by-votes longest-token branch declared first. Route: delegated writer (context backstop).
T2 (S2) — Remove top-4 slice in routerManifestFor + doc comment correction. Route: delegated writer.
T3 (S3) — Closure: OCR review of diff, full `make nim-test` + build; commit after fixes. Route: parent.

## Log

L1 (2026-12-16, user verbatim): "acabo de hacer el push, vamos con el siguiente slice de la lista" — scope confirmed by selection: "Sin cap fijo (recomendado)". Preceding: token ordering committed `fb9c46e` + evidence `2bad219`, pushed by user; RDD on that candidate: medium, not due (under_budget). Parent context past the 150k backstop: implementation delegated per backstop rule.
L2 (2026-12-16): T1+T2 done by delegated writer — RED first (both new pins failed at `routes.len == 5`, actual 4, while the slice was active), then the `min(4, clusters.len)` slice removed (`branches` -> `clusters` throughout `routerManifestFor`) and the doc comment corrected (no fixed cap; callers pass only translatable clusters and gate on `skillGraphProblems`, verified against `distilledManifestFor`). The old capped-at-4 pin inverted to every-branch-present (5 routes, labels/tokens); composition pin proves a fifth-by-votes longest-token branch declares first. Parent spot-checked the diff (no top-4 wording left in the file) and re-ran compiled binaries: test_skilldistill 99 OK, test_skillgen 32 OK, 0 FAILED. Status: T1+T2 done.
L3 (2026-12-16): T3 done — OCR review of the diff clean (0 findings, 1 file reviewed). Full `make nim-test` PASS + `make nim-build` clean on the final tree. Residuals unchanged: unconditional-route opacity, dynamic best-match runtime selection, vote ranking itself, branch-count performance bounds beyond the existing execution window. Status: done.
L4 (2026-12-16): Committed as `4c683b3` on `main` (push by user). RDD `gentle_review_run` on the committed range: medium, not due (under_budget), no lineage started.
