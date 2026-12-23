# Capability draft on partial sync (issue #1, slice 1)

Fix the propagated Python-half texts in Nim surfaces and make the Nim agent
draft a capability request autonomously when a requested Google Calendar
sync cannot be done. Google write sync itself is slice 2, a later issue.

Slice boundary: slice 1 = 9728cb2 (texts) + 0a740e5 (trigger); slice 2 (the
Google write port) comes afterwards in its own issue.

## Specs

- S1: Ask Waku in chat to create and sync an event to a named non-primary Google calendar: the reply must never claim Google sync unless a Google write tool confirmed it
- S2: The same turn creates exactly one capability_request draft with goal, missing capability, attempted tools and expected outcome filled from the blocked request
- S3: The final message gives the draft path or id and states that nothing was published, and the model creates no GitHub issue
- S4: Nim guidance must not claim WAKU_GOOGLE_CALENDAR=1 enables Google sync while sync is unported, so the shared integrations text and the Nim create_event local-only result must match Nim behavior
- S5: Control case: asking for todays events, an available capability, creates no draft
- S6: The draft contains no credentials, tokens, conversation transcript, or real calendar identifier or email address

## Tasks

- T1 (S4) — Correct propagated texts: data/integrations.toml google_calendar `what` truthful for both halves; Nim `create_event` local-only result and tool descriptions; capability_request tool description. Route: delegated writer. Commit: 9728cb2.
- T2 (S1-S3, S5) — Autonomous draft trigger: opt-in deterministic guard in the top-level loop only (user asked Google sync + create_event result local-only + no draft yet => one forced continuation instructing a single capability_request draft, bounded once); partial-success rule in capability-request skill and SOUL copies (session.nim + memory_admin.nim kept in sync). Route: delegated writer. Commit: 0a740e5.
- T3 (S1-S6) — Deterministic tests first (RED): calendar local-only strings, loop guard fires/does-not-fire/control/subloop-off/already-drafted, integration row text, skill trigger terms. Route: delegated writer with T1-T2. Commit: 9728cb2 + 0a740e5.
- T4 (S1-S3, S5) — Live acceptance: rerun probes A (natural language), B (sync_to_google_calendar named) and control (today's events) against the rebuilt binary in temp homes; exactly one draft in A/B, none in control, honest replies, nothing published. Route: parent. Commit: n/a (evidence in Log).
- T5 (S4) — Full check and rebuild: `make nim-test` plus affected Python deterministic integrations tests if shared row text changed them; fix docs the change makes false; `make nim-build` and smoke the new binary. Route: parent. Commit: 9728cb2 + 0a740e5 (evidence L8).

Risk: item 3 (shared loop and shared integrations row are consumed by unrequested paths: duplicate-check subagent loop, graph nodes, Python-half Connections rendering). The guard must be opt-in and off by default outside the top-level chat turn.

## Log

- L1 (2026-12-23): "ahora la idea es que tu la planifiques, la implementes, la testees y reconstruyas la aplicación."
- L2 (2026-12-23): "vamos primero con la rebanada 1. La segunda parte la montamos después"
- L3 (2026-12-23): Evidence — two live probes (natural prompt; direct sync_to_google_calendar naming) in temp homes: agent called only create_event, honestly said local-only/not synced, created NO capability_request draft either time, and wrongly advised WAKU_GOOGLE_CALENDAR=1 would sync. Explicitly ordered draft succeeded with exact fields. Draft cr_c391c9b97d744268 checked (verdict new, after one budget-exhausted attempt) and published by the user as jdelgadoalfonso/waku-agent#1.
- L4 (2026-12-23): Explorer map — capability_request always registered (nim/src/registry.nim:151, tags capability; gate log line is the memory gate, unrelated); skill not loaded because "Google Calendar sync" shares 0-1 words with its description (memory_live scoredSkills needs >=2); runLoop (loop.nim:229-340) has no post-tool hook, natural end at :312-314; propagated texts at data/integrations.toml:142 and nim/src/calendar.nim:204-211.
- L5 (2026-12-23): Implemented (worker T1-T3, parent-reviewed diff): truthful shared row text, local-only create_event result without enable-flag claims, opt-in partialSyncGuard enabled only in runFullTurn (app.nim), partial-success rule in skill + both defaultSoul copies. Focused suites GREEN (worker) incl. Python skill-triggers/integrations 110 passed. `make nim-build` OK (nim/waku, version 0.0.1).
- L6 (2026-12-23): Live acceptance T4 PASS — probe A (natural) drafted exactly one (cr_d52a6cb6276b3c9a), probe B (sync_to_google_calendar named) exactly one (cr_9aa1521a8c404938), control C (today's events) none; all replies honest local-only with draft path and nothing published; draft JSONs contain no tokens/credentials/emails. Full `make nim-test`: single failure, test_repo_gates .env.example parity (line 96) because regeneration was blocked by safety policy and the user has not yet run it; the 40 suites after test_repo_gates rerun separately all pass (fail=0). T5 commit pending the .env.example regeneration.
- L7 (2026-12-23): Independent verification PASS on S1-S6 (guard containment verified statically: single opt-in at nim/src/app.nim:355, sub-loops keep default false; focused suites re-run 170 OK / 0 failed; Python half untouched). Verdict: safe to commit once .env.example is regenerated. Follow-ups accepted, not blockers: (a) no test pins sub-loop call sites keeping the guard off, (b) a same-turn capability_request check-only call suppresses the draft guard, (c) guard also live on other runFullTurn callers (dashboard/triage full are genuine top-level turns; brief inert; arena theoretical). Parent also scoped the pre-existing docs/roadmap.md upgrade-path row to the Python half.
- L8 (2026-12-23): Closed slice 1 — .env.example regenerated by the user, test_repo_gates green, commits 9728cb2 (texts, incl. regenerated env example) and 0a740e5 (trigger) on feat/capability-request-phase1. Issue stays open: slice 2 (Google write sync port) remains.
