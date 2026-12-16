# skilldistill-router-word-boundary

Word-boundary router tokens (S13b residual): a `contains` route condition matches its token as a whole word, not as a substring.
Branch: `main` (own repo). Runner: `make nim-build` + `make nim-test`; OCR review of the diff before commit (user pattern 2026-12-16).

## Specs

S1 — User verbatim (2026-12-16): "acabo de hacer el push, vamos con el siguiente slice de la lista"; scope selected: "Solo substring word-boundary (recomendado)" — "El contains pasa a palabra completa: 'cat' deja de casar dentro de 'education'. Mismo sitio del slice de mayúsculas (genCondition) + bump de versión de template." Preceding: case-insensitive contains landed `0413e5b` with this residual explicitly OUT ("substring false positives like \"education\" containing \"cat\"", `odd/tasks/skilldistill-router-tokens.md` S2); ambiguous `11edd2a`, majority `3ca63fc`, suffix `b742496`, provenance remap `c529ab7` landed since. Check: this document, its Engram mirror, and the todo exist before the first write.

S2 — In scope: in generated router code (`genCondition`, `nim/src/graph/skillgen.nim`), a `contains` route condition matches when the (lowercased) condition token occurs as a whole word in the (lowercased) runtime message: maximal `[a-z0-9]+` runs compared for equality with the token, so case-insensitivity from `0413e5b` is preserved, punctuation/edge boundaries count (`"CATS."` hits token `cats`), and substrings never match (`education` does not hit `cat`). The generated-code mechanism is the implementer's choice within the generated template (e.g. a small `containsWord` helper emitted into every generated module over a padded-contains expression); the template version constant MUST bump so no stale compiled skill survives, and the skillcache golden pin MUST be updated with the new version/hash (verify the recomputation method against the previous version's known hash before trusting the new one, per the `0413e5b` slice). Other ops (`eq`, `len_gt`, `len_lt`) stay exact. Check: generated-source pin updated RED-first; compiled-router behavior pins: `education` does not take the `cat` branch, `my cat naps` and `CATS.` do; all existing router-induction and skillcache suites pass (hash pin updated, nothing weakened).
Explicitly OUT (named residuals, never silently claimed fixed): both-tokens-match ordering (first-match-wins declaration order stays), top-4 branch cap, unconditional-route opacity. Check: residuals stay named in Log.

S3 — Constraints: RED-first per rule; deterministic tests in `nim/tests`; no new dependencies; `waku/` untouched; OCR diff review before commit, commit after OCR fixes per the user's standing pattern, push by the user. Check: full `make nim-test` green at closure.

## Tasks

T1 (S2) — RED pins: generated word-boundary expression; compiled behavior (`education` misses, `my cat naps`/`CATS.` hit). Route: delegated writer (context backstop).
T2 (S2) — Word-boundary `contains` in generated code + template version bump + skillcache golden update + doc comments. Route: delegated writer.
T3 (S3) — Closure: OCR review of diff, full `make nim-test` + build; commit after fixes. Route: parent.

## Log

L1 (2026-12-16, user verbatim): "acabo de hacer el push, vamos con el siguiente slice de la lista" — scope confirmed by selection: "Solo substring word-boundary (recomendado)". Preceding: provenance remap committed `c529ab7` + evidence `88e4fa9`, pushed by user; RDD on that candidate: medium, not due (under_budget). Parent context past the 150k backstop: implementation delegated per backstop rule.
L2 (2026-12-16): T1+T2 done by delegated writer — RED first (generated-source pin missing `containsWord`; compiled behavior pin failed: `education` hit substring guard `cat`; skillcache golden failed on version/hash after bump). Then: `genCondition` emits `containsWord(lower(message), lower(token))` with a small `[a-z0-9]+` run-equality helper emitted into every generated module, `skillTemplateVersion` 5->6, skillcache golden updated to `A6103F460D75F46E` (method verified by reproducing known v4 `A6103D460D75F108` and v5 `A6103E460D75F2BB` hashes in python FNV-1a first; Nim failure output matched independently). Other ops exact; no skilldistill.nim doc change needed (no substring claim there). Parent spot-checked the production diff and re-ran the three compiled suite binaries: test_skillgen 31 OK, test_skillcache 33 OK, test_skilldistill 95 OK, 0 FAILED. Status: T1+T2 done.
L3 (2026-12-16): T3 done — OCR review of the diff clean (0 findings, 1 file reviewed). Full `make nim-test` PASS + `make nim-build` clean on the final tree. Residuals unchanged: both-tokens-match ordering, top-4 branch cap, unconditional-route opacity. Status: done.
L4 (2026-12-16): Committed as `c68ffc1` on `main` (push by user). RDD `gentle_review_run` on the committed range: medium, not due (under_budget), no lineage started.
