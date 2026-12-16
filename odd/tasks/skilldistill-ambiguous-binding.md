# skilldistill-ambiguous-binding

Ambiguous repeated-tool binding (S12 residual): an execution only supports an aligned candidate when every bound tool/delegation step has a single fold-compatible occurrence.
Branch: `main` (own repo). Runner: `make nim-build` + `make nim-test`; OCR review of the diff before commit (user pattern 2026-12-15).

## Specs

S1 — User verbatim (2026-12-16): "vamos a retomar lo último que estabamos haciendo"; slice selected: "Binding ambiguo tools repetidas" (over umbral >50% alineación, remap de procedencia en alineados, router substring/both/cap-4). Preceding context: A1 adjacency landed `d745965`; residuals named in `odd/tasks/skilldistill-alignment.md` S2 OUT. Check: this document, its Engram mirror, and the todo exist before the first write.

S2 — In scope: in `alignedClusters` support counting (`nim/src/graph/skilldistill.nim`), after the A1 interior-omission check passes for the greedy earliest embedding, skip the execution's support (and its argKeys/litArgs/taint folds) when a bound tool/delegation step has an alternative occurrence in the same execution that (a) carries the same signature key, (b) sits after the previous bound step and is not the bound step, (c) lets the remaining candidate steps still embed after it, and (d) differs from the bound step in its fold triple (argKeys, litArgs by `sameConstant`, taint keys). Llm candidate steps are never checked (their fold triple is empty and their multiplicity is benign, e.g. trailing llm steps). Check: a repeated `search_web` whose second occurrence carries a different literal no longer supports `llm>tool:search_web>llm` (count drops, literal folds only from unambiguous executions); an identical-args retry still supports; a trailing repeat that cannot complete the remaining candidate still supports; A1 fixtures keep their counts.
Explicitly OUT (named residuals, never silently claimed fixed): >50% majority threshold, suffix/final-llm binding ambiguity, provenance step remap in aligned clusters, router substring/both-token/cap-4 tokens, LCS candidate-generation choice among repeated occurrences (candidate folds are recomputed across supports, so generation choice does not reach emission). Check: residuals stay named in Log.

S3 — Constraints: RED-first per rule; deterministic tests in `nim/tests`; no new dependencies; `waku/` untouched; OCR diff review before commit, commit after OCR fixes per the user's standing pattern (2026-12-15), push by the user. Check: full `make nim-test` green at closure.

## Tasks

T1 (S2) — RED pins in test_skilldistill.nim S12 suite: fold-distinct repeat refuses support, identical retry supports, trailing repeat supports. Route: parent inline.
T2 (S2) — Ambiguity skip in alignedClusters support loop + fold-triple/suffix helpers + doc comment update. Route: parent inline.
T3 (S3) — Closure: OCR review of diff, full `make nim-test` + build; commit after fixes. Route: parent.

## Log

L1 (2026-12-16, user verbatim): "vamos a retomar lo último que estabamos haciendo" — slice confirmed by selection: "Binding ambiguo tools repetidas". Explorer subagent unavailable (configured model `muse-ember-1.1-free` deprecated by opencode-go, 410); parent mapped inline read-only instead: `embeddingPositions` greedy earliest at skilldistill.nim:682, folds consumed at alignedClusters support loop (~:803), A1 interior-omission check immediately before.
L2 (2026-12-16): T1 RED observed — new pin fails `found.count == 2` (ambiguous executions counted, count 4) while the benign pin passes. One premise corrected by evidence: an identical retry carrying a provenance-distinctive string (`cats`) is NOT fold-identical — the classifier marks the second occurrence derived from the first, so taint differs and the binding is ambiguous on taint too. Benign pin now uses a non-distinctive value (`x1`), where the retry folds identically.
L3 (2026-12-16): T2 done — `hasAmbiguousBinding` + `suffixEmbeds`/`sameFold` helpers after `embeddingPositions`; support loop skips ambiguous executions right after the A1 interior-omission check; `alignedClusters` doc updated. Focused suite green incl. both new pins and all prior S12 pins (counts unchanged). Status: T1+T2 done.
L4 (2026-12-16): T3 done — OCR review of the diff clean (0 findings, 1 file reviewed; OCR backend model fixed from deprecated `muse-ember-1.1-free` to `muse-ember-1.1` in the local user config with explicit user authorization, outside this repo). Full `make nim-test` PASS + `make nim-build` clean on the final tree. Residuals unchanged: >50% threshold, suffix/final-llm binding, provenance remap in aligned clusters, router substring/both-token/cap-4. Status: done.
L5 (2026-12-16): Committed as `11edd2a` on `main` (push by user). RDD assess: medium, native tier unassessable on the untracked-bearing candidate, plan `writerSelfVerification` with no independent verifier and no escalation; no native review started.
