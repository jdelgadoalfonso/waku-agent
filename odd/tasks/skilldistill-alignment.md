# skilldistill-alignment

Subsequence alignment soundness (S12): an execution only supports an aligned candidate when no tool/delegation step is omitted between consecutive embedded candidate steps.
Branch: `main` (own repo). Runner: `make nim-build` + `make nim-test`; OCR review of the diff before commit (user pattern 2026-12-15).

## Specs

S1 — User verbatim (2026-12-15): "vamos a ello" (after "vamos con el caso de \"los tokens del router inducido\" y luego nos ponemos con la \"alineación por subsecuencia\""); scope selected: "A1 adyacencia solo-llm (recomendado)" — "Sin apoyo si entre pasos del embedding se omite una tool/delegación; llm intermedios tolerados. Umbral ≥2 intacto y ranking count 3→2 en el pin existente." Check: this document and the todo exist before the first write.

S2 — In scope: in `alignedClusters` support counting, skip an execution's support (and its argKeys/litArgs/taint folds) when any gap between consecutive `embeddingPositions` contains a tool or delegation step; llm-only interior gaps still support. Support threshold stays >=2; greedy binding unchanged. The "majority" wording in doc comments is corrected to the real >=2-of-<=48-window rule. Check: runB-shaped fixture (interior fetch_url omission) no longer supports; llm-only-gap execution still supports; clean supporters still literalize when a disqualified execution carried taint; ranking pin moves count 3->2.
Explicitly OUT (named residuals): strict consecutiveness, >50% majority threshold, ambiguous repeated-tool binding, suffix/final-llm binding, omitted trailing-step coverage claims. Check: residuals stay named in Log, never silently claimed fixed.

S3 — Constraints: RED-first per rule; deterministic tests in nim/tests; no new dependencies; `waku/` untouched; OCR diff review before commit; commit only on user say-so. Check: full `make nim-test` green at closure.

## Tasks

T1 (S2) — Adjacency skip in alignedClusters support loop + majority relabel + S12 pins updated/added. Route: parent inline.
T2 (S3) — Closure: OCR review of diff, full suite; commit on user say-so. Route: parent.

## Log

L1 (2026-12-15, user verbatim): "vamos a ello" — scope confirmed by selection: "A1 adyacencia solo-llm (recomendado)". Preceding: router tokens committed `0413e5b` (unpushed, 1 ahead of origin/main eb33fe4); explorer design map ranked adjacency first, majority threshold and ambiguous binding below it.
L2 (2026-12-15): T1 done — support counting skips executions whose embedding gaps contain tool/delegation steps (llm gaps still support); ranking pin count 3->2 with fixture comment updated; new pins: interior tool/delegation omission, llm-only gap supports (distinguishes A1 from strict consecutiveness), disqualified execution's taint does not veto clean literal. "Majority" wording corrected to the real >=2 rule at all three sites. Status: done.
L3 (2026-12-15): OCR review of diff clean (0 findings). Full `make nim-test` PASS + nim-build clean. Commit pending user say-so. Residuals named: >50% threshold, ambiguous repeated-tool binding, suffix/final-llm binding. Status: T2 done.
L4 (2026-12-15): Pre-commit OCR re-run at user request ("antes ocr y luego commit despues de arreglos"): clean, 0 findings, no fixes needed. Committed on user instruction chain.
