# skilldistill-majority-threshold

Majority support for subsequence alignment (S12 residual): an aligned candidate is kept only when a strict majority of the windowed executions support it.
Branch: `main` (own repo). Runner: `make nim-build` + `make nim-test`; OCR review of the diff before commit (user pattern 2026-12-15/16).

## Specs

S1 — User verbatim (2026-12-16): "acabo de hacer el push, vamos con el siguiente slice de la lista". Next in the residual list (after ambiguous binding `11edd2a`): "umbral >50% en alineación", named in `odd/tasks/skilldistill-alignment.md` S2 OUT and `odd/tasks/skilldistill-router-tokens.md` T3 ("support threshold (today >=2 of a 48-window)"). Check: this document, its Engram mirror, and the todo exist before the first write.

S2 — In scope: in `alignedClusters` (`nim/src/graph/skilldistill.nim`), replace the `support < 2` keep rule with a strict-majority rule over the already-windowed group (newest <=48 executions of the skill): keep the candidate only when `support * 2 > group.len`. Exact clusters (`consensusClusters`, count >= 2) are untouched — identical signatures are stronger evidence than subsequences, and the exact threshold was never named in this residual. Doc comments stating the old >=2-of-window rule are corrected at every site. Check: 2-of-5 clean support no longer keeps `llm>tool:search_web>llm`; 3-of-5 does; ranking, A1, ambiguity and taint pins keep passing (fixtures whose groups grew/shrank to stay representative are rebalanced, counts re-derived, never weakened); exact-cluster and router-induction behavior unchanged.
Explicitly OUT (named residuals, never silently claimed fixed): suffix/final-llm binding ambiguity, provenance step remap in aligned clusters, router substring/both-token/cap-4 tokens, exact-cluster threshold, ranking order among majority candidates. Check: residuals stay named in Log.

S3 — Constraints: RED-first per rule; deterministic tests in `nim/tests`; no new dependencies; `waku/` untouched; OCR diff review before commit, commit after OCR fixes per the user's standing pattern, push by the user. Check: full `make nim-test` green at closure.

## Tasks

T1 (S2) — RED pins: minority support (2-of-5) absent, majority (3-of-5) present; rebalance affected fixtures (ambiguous-binding group 4->3, exact-loop-only rescue group grows supporters). Route: parent inline.
T2 (S2) — Strict-majority keep rule in alignedClusters + doc-comment corrections. Route: parent inline.
T3 (S3) — Closure: OCR review of diff, full `make nim-test` + build; commit after fixes. Route: parent.

## Log

L1 (2026-12-16, user verbatim): "acabo de hacer el push, vamos con el siguiente slice de la lista" — slice: umbral >50% en alineación. Preceding: ambiguous binding committed `11edd2a` + evidence `1c0b5eb`, pushed by user; RDD assess on that candidate: medium, review not due (under budget). Parent inline mapping (explorer subagent still unavailable, obs 880): keep rule at skilldistill.nim `support < 2`; S17 aligned-fallback fixture is group 3 / support 2 and stays valid under strict majority.
L2 (2026-12-16): T1 RED observed — new strict-majority pin fails pre-fix only (minority counts kept). Two fixture premises corrected by evidence: (a) without runB as LCS bridge no `llm>tool:search_web>llm` candidate is generated; (b) copied runA runs form a translatable exact cluster that preempts the aligned rescue, and a doubled leading llm collapses into a runA clone. Rebalanced with unique-signature supporters: ambiguous group 4->3 (still 2-of-3), rescue group 5->7 with 4 supporters.
L3 (2026-12-16): T2 done — keep rule `support * 2 <= group.len` skip in alignedClusters + doc-comment correction ("at least 2" -> strict majority of the windowed executions); exact clusters untouched. Focused suite green incl. new majority pin (2-of-5 and 2-of-4 dropped, 3-of-5 kept) and all prior S12/S17 pins. Status: T1+T2 done.
L4 (2026-12-16): T3 done — OCR review of the diff clean (0 findings, 1 file reviewed). Full `make nim-test` PASS + `make nim-build` clean on the final tree. Residuals unchanged: suffix/final-llm binding, provenance remap in aligned clusters, router substring/both-token/cap-4, exact-cluster threshold. Status: done.
L5 (2026-12-16): Committed as `3ca63fc` on `main` (push by user). RDD `gentle_review_run` on the committed range: medium, not due (under_budget), no lineage started.
