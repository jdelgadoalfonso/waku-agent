# skilldistill-router-token-order

Both-token ordering in induced routers (S13b residual): token branches are declared by descending token length so a message matching two guards routes to the more specific (longer-token) branch.
Branch: `main` (own repo). Runner: `make nim-build` + `make nim-test`; OCR review of the diff before commit (user pattern 2026-12-16).

## Specs

S1 — User verbatim (2026-12-16): "acabo de hacer el push, vamos con el siguiente slice de la lista"; scope selected: "Reordenar por especificidad (recomendado)" — "Las ramas se declaran por longitud de token descendente (empate: orden por votos), así un mensaje con dos tokens va a la rama de token más largo. Sin tocar la lógica generada ni la caché." Preceding: word-boundary contains landed `c68ffc1` with both-token ordering explicitly OUT (`odd/tasks/skilldistill-router-word-boundary.md` S2); router generated code is first-match-wins in declaration order (`genRouterNode`, `nim/src/graph/skillgen.nim`). Check: this document, its Engram mirror, and the todo exist before the first write.

S2 — In scope: in the S13b induction (`nim/src/graph/skilldistill.nim`), after branch selection (top-4 by vote, unchanged) and token induction, declare the token-carrying branches in descending token-length order, ties broken by the existing vote order (stable). Tokenless (unconditional) branches keep their relative order after all token branches, as today. The manifest route order changes, so cache keys change naturally; generated code, template version, and runtime selection logic are untouched. Check: a two-branch induction where the higher-vote branch's token is shorter (`cat`, 3) than the lower-vote branch's (`cats`, 4) declares the `cats` branch first; a runtime message containing both words routes to the `cats` branch; equal-length tokens keep vote order; single-token messages route exactly as before; existing router-induction pins keep their outcomes (branch indices/names updated only where the new declaration order legitimately renames them).
Explicitly OUT (named residuals, never silently claimed fixed): top-4 branch cap, unconditional-route opacity, dynamic best-match runtime selection, vote ranking itself. Check: residuals stay named in Log.

S3 — Constraints: RED-first per rule; deterministic tests in `nim/tests`; no new dependencies; `waku/` untouched; OCR diff review before commit, commit after OCR fixes per the user's standing pattern, push by the user. Check: full `make nim-test` green at closure.

## Tasks

T1 (S2) — RED pins: declaration order by token length desc (tie vote order), both-words message routes to longest-token branch, tokenless branch stays last. Route: delegated writer (context backstop).
T2 (S2) — Stable specificity ordering of token branches in induction + doc comments. Route: delegated writer.
T3 (S3) — Closure: OCR review of diff, full `make nim-test` + build; commit after fixes. Route: parent.

## Log

L1 (2026-12-16, user verbatim): "acabo de hacer el push, vamos con el siguiente slice de la lista" — scope confirmed by selection: "Reordenar por especificidad (recomendado)". Preceding: word-boundary contains committed `c68ffc1` + evidence `737326c`, pushed by user; RDD on that candidate: medium, not due (under_budget). Parent context past the 150k backstop: implementation delegated per backstop rule.
L2 (2026-12-16): T1+T2 done by delegated writer — RED first (declaration-order pins failed pre-fix: shorter-token branch declared first by votes; compiled both-words message routed to the shorter guard `b1` instead of `cats`). Then: `routerManifestFor` precomputes per-branch manifests/tokens, stable-sorts token branches by descending token length (ties keep vote order), appends tokenless branches in original order; emitted with declaration-order `b<N>` indices. No existing expectation changed (existing induction tokens are equal-length 4/4, so vote order already matched). Parent spot-checked the production diff and re-ran compiled binaries: test_skilldistill 98 OK, test_skillgen 32 OK, 0 FAILED. Status: T1+T2 done.
L3 (2026-12-16): T3 done — OCR review of the diff clean (0 findings, 1 file reviewed). Full `make nim-test` PASS + `make nim-build` clean on the final tree (first suite launch stopped and cleanly rerun after a parent log-path typo in the launch command; result from the clean rerun only). Residuals unchanged: top-4 branch cap, unconditional-route opacity, dynamic best-match runtime selection, vote ranking itself. Status: done.
L4 (2026-12-16): Committed as `fb9c46e` on `main` (push by user). RDD `gentle_review_run` on the committed range: medium, not due (under_budget), no lineage started.
