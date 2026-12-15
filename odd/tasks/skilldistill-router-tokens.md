# skilldistill-router-tokens

Router token case fix: induced guards lower-case their tokens while the generated router matched case-sensitively, so "CATS" missed its branch. Next in sequence: subsequence alignment soundness.
Branch: `main` (own repo). Runner: `make nim-build` + `make nim-test`; OCR review of the diff before commit (user pattern 2026-12-15).

## Specs

S1 — User verbatim (2026-12-15): "vamos con el caso de \"los tokens del router inducido\" y luego nos ponemos con la \"alineación por subsecuencia\"". Check: this document and the todo exist before the first write.

S2 — Router tokens: `contains` route conditions match case-insensitively in generated code (both haystack and needle lowered at generation in `genCondition`, skillgen.nim), because induction emits lowercase tokens (messageWords) while runtime messages keep their case. Other ops (eq, len_gt, len_lt) stay exact. Template version bumps so no stale .so survives. Check: generated-source pin for the lowered contains expression; existing compiled-router tests still compile/run; full suite green.
Explicitly OUT of this slice: word-boundary token matching (substring false positives like "education" containing "cat"), both-tokens-match ordering, unconditional-route opacity, dropped 5th+ branch at the top-4 cap. Check: named here, handled (or not) in the alignment slice, never silently claimed fixed.

S3 — Constraints: deterministic tests in nim/tests; no new dependencies; `waku/` untouched; OCR review of diff before commit; commit only on user say-so. Check: per-task evidence in Log.

## Tasks

T1 (S2) — genCondition contains lowered both sides + skillTemplateVersion bump + validator doc note; test_skillgen pin updated RED-first. Route: parent inline.
T2 (S3) — Closure: OCR diff review + full `make nim-test`. Route: parent.
T3 (next, separate design) — Subsequence alignment soundness: support threshold (today >=2 of a 48-window), omitted-step coverage, repeated-tool binding. Route: design first, then implement on user go.

## Log

L1 (2026-12-15, user verbatim): "vamos con el caso de \"los tokens del router inducido\" y luego nos ponemos con la \"alineación por subsecuencia\"". Preceding context: provenance slice committed `eb33fe4` and pushed (origin/main = eb33fe4); explorer map ranked router token case/substring/both-token/dropped-branch as cause 4, alignment coverage as cause 3.
L2 (2026-12-15): T1 done — genCondition `contains` lowered on both sides, skillTemplateVersion 4->5, validator doc note; test_skillgen pin RED-first then green. OCR pre-commit pass found one medium: the skillcache golden pin still asserted version 4 (hash A6103D460D75F108); updated to 5 / A6103E460D75F2BB (v4 value reproduced in python FNV before trusting the v5 recompute). Focused suites (skillgen/skillcache/skilldistill) green; full `make nim-test` PASS. Commit pending user say-so. Status: T1+T2 done.
