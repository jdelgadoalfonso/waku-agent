# skilldistill-provenance

Provenance-aware distillation emission: classify each tool arg's source at harvest, template only from proven sources, refuse the inexpressible, and never literalize a value some execution drew from user data.
Branch: `main` (own repo; local commits per slice on user say-so). Runner: `make nim-build` + `make nim-test`; OCR review of the diff before commit (user pattern 2026-12-15).

## Specs

S1 — User verbatim (2026-12-15): "vamos al siguiente paso"; scope selected: "Completo con flags de truncamiento" — "Lo anterior más enriquecer trazas (reply_truncated/args_truncated en loop/observe) para distinguir desconocido-por-truncamiento de constante." Preceding context: validator gate at emission landed as `52db423`; provenance deferred with named follow-up. Check: this document, branch state, and todo exist before first write.

S2 — In scope: (a) Trace flags: `reply_truncated:true` on llm events whose excerpt was cut (loop.nim `addLlmCapture`); `args_truncated:true` on v2 tool lines whose args were stringified by the 500-char cap (observe.nim `traceRecord`). No prompt bodies, no worker args — privacy designs kept. (b) Harvest classifier: per tool arg key, whole-value then substring match against user message (threaded into `executionSteps`/`executionRecord`), prior tool args, prior tool outputs, prior llm reply excerpts (merged per collapsed llm step); recorded value-free as `ProvArg{key, src, step}` on `StepDesc` (`psMessage` step -1, `psStepArg`, `psStepOutput`, `psStepLlmText`); no match = no entry. Signatures stay value-free. (c) Folds: exact consensus keeps unanimous `(key,src,step)` and unions per-step tainted keys (matched a data source in >=1 execution); aligned clusters union taint only (no step remap chosen in this slice — templating stays legacy there, veto still applies). (d) Emission (exact path): literalize an S17 constant only when its key is untainted in the cluster; template a unanimously-proven arg from its true source key (message or that step's outKey), keeping the legacy source key declared in inKeys; a unanimous prior-arg-sourced arg refuses by name in the pre-pass. Check: every rule pinned by a named deterministic test; benign shapes byte-identical where provenance is unknown.
Explicitly OUT: prompt-body recording, worker-arg recording, alignment step remapping in this slice, router token/case fixes, coverage claims for omitted steps. Check: out-of-scope items named in Log, never silently claimed.

S3 — Method: RED-first per behavior (reproduce the unsound emission before fixing); one root mechanism per site; deterministic offline tests in nim/tests; `waku/` frozen half untouched; no new dependencies. Check: per-task RED/GREEN evidence in Log; full `make nim-test` green at closure.

## Tasks

T1 (S2a) — Trace flags: `reply_truncated` in loop.nim addLlmCapture; `args_truncated` in observe.nim traceRecord; pinned by existing loop/observe suites. Route: parent inline.
T2 (S2b) — Harvest classifier: ProvSrc/ProvArg + StepDesc.provArgs + message threading in executionRecord/executionSteps + classifier over collapsed steps. Route: parent inline (design from explorer map 2026-12-15).
T3 (S2c) — Folds: intersectProvenance (unanimous) + taintedKeys union in consensusClusters; taint-only union in alignedClusters (provArgs dropped there). Route: parent inline.
T4 (S2d) — Emission: literal veto by taint; true-source templating with inKeys union (legacy sourceKey always declared); psStepArg refusal in pre-pass. Route: parent inline.
T5 (S3) — Closure: OCR review of the diff, full `make nim-test` on final tree; commit only on user say-so. Route: parent.

## Log

L1 (2026-12-15, user verbatim): "vamos al siguiente paso" — scope confirmed by selection: "Completo con flags de truncamiento". Preceding context: MCP deadline + OCR lows + brief hang fix committed (`7894380`, `58d5725`, unpushed); skilldistill validator gate committed (`52db423`, OCR clean). Explorer design map (2026-12-15): message + main-loop tool args/outputs already in traces (uncapped outputs; args object lost past 500 chars), reply_excerpt <=1000 runes usually absent on tool_use iterations, prompt bodies never recorded by design. Push of the 3 local commits remains pending user decision.
L2 (2026-12-15): T1 done — `reply_truncated` when the llm excerpt is cut (loop.nim addLlmCapture) and `args_truncated` when traceArgs stringifies past 500 chars (observe.nim traceRecord); RED first in test_loop/test_observe, then green. Status: done.
L3 (2026-12-15): T2+T3 done — ProvArg{key,src,step,exact} on StepDesc, classifier in executionSteps (message threaded from harvest at distilledManifestFor), unanimous provenance fold + per-step argTaints union in consensusClusters, taint-only fold in alignedClusters (provArgs dropped = no remap this slice). Status: done.
L4 (2026-12-15): T4 done — literal veto by taint, true-source templating (legacy sourceKey always declared), prior-arg-sourced refusal in pre-pass. Existing S17 empty-string test caught an empty-message collision in the classifier; guarded with message.len > 0. Status: done.
L5 (2026-12-15): OCR round 1 on the diff: 5 findings (medium x2, high x3) — whole-vs-substring source-major shadowing, no distinctiveness guard on prior-arg equality, no substring path for prior args, truncation flags unconsumed, substring hits templating whole blobs. All fixed: two-phase matching (whole across all sources, then substring), distinctive-string guard for prior-arg, exact flag on ProvArg, psTruncated consumption of both flags, extraction-from-output/llm-text refusal. Pins added per finding. Status: done.
L6 (2026-12-15): OCR round 2 clean (0 findings, 3 items). Full `make nim-test` PASS on final tree + nim-build clean. Commit pending user say-so. Status: T5 done.
L7 (2026-12-15): Pre-commit OCR re-run (user request): 1 low — traceRecord copied an incoming stale args_truncated flag through even when args stayed a short object. Fixed: delete the flag when tracedArgs is not stringified (hasKey-guarded; std/json delete raises on missing keys), pinned in test_observe. Focused suites green; full suite was green pre-fix on the unchanged rest.
