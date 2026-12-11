# Known bugs found in session (2026-12-11) — pending correction

Evidence from the user's live screenshots and the resource monitor.
Ordered by proposed fix sequence; prioritise with the user first.

## Visualization (waterfall)

- B1. Duplicate `delegate_agent` node rows: a successful delegated turn
  draws the 31.2s node twice (orchestrator engine `node_end` plus the
  worker-forwarded step at completion). Cosmetic but confusing.
  Fix direction: dedupe node rows by (node, agent, span) in stepRow
  or stop forwarding the synthesized worker step when the engine row
  already covers it.
- B2. Headline graph segment mismatch: turn headline read
  `graph gather: scan_github → … → synthesize · 11.5s` while every row
  was triage/brief. `graphOf` picks the wrong `graph_end` segment.
  Fix direction: prefer the root/first graph of the turn (triage) or
  the segment containing the delegation.
- B3. New waterfall spans (node/agent/cost) have no `.wf-*` colour
  rule (style.css) and fall back to the default fill.
  Fix direction: add span colour rules in style.css.

## Content / robustness (briefing quality)

- B4. GROUNDED NUMBERS: FAIL on both briefing attempts (the 13:20
  fail-open turn and the 13:22 delegated success); the later full
  follow-up passed. Brief asserts numbers not backed by its tool
  outputs. Fix direction: audit reply claims vs gmail_read outputs in
  the trace DETAILS; then prompt/tool-result shaping (e.g. brief
  prompt must only cite figures present in tool text) or judge tuning.
  Fix chosen by user (2026-12-11): raise sanitized excerpt cap to
  4000 runes AND mark truncation explicitly (`output_truncated`);
  grounded_numbers returns n/a instead of FAIL when the check fails
  while any source tool evidence is marked truncated. Live evidence:
  latest delegated turn scored 13/17 missing 5.439, 3.758, 74 —
  figures deep inside gmail_read bodies beyond the 1000-rune excerpt.
- B5. Brief provider error = instant worker death, no retry: one
  transient upstream error (`Provider returned error`, 13:20) killed
  the delegation; fail-open saved the user at full-loop cost.
  Fix direction: bounded retry with backoff on transient provider
  errors inside the worker loop seam.
- B6. Brief failure loses partial work: a raising brief loop emits a
  single error line — partial usage and tool events already spent are
  discarded (plugin worker books partial spend via PluginFailed; brief
  has no equivalent channel).

## Performance (observed live)

- B7. Idle dashboard recomputes payloads over all trace files every
  poll cycle: monitor showed periodic 9–17% single-core bursts every
  ~15–45s in steady state, RSS oscillating 37–57MB (mimalloc return).
  Fix direction: cache/incremental trace reads in statusPayload and
  observability payload (mtime-keyed), measure before/after.

## UX residuals (declared during the link phases)

- B8. Live card link gap: if buildReceipt itself raises, the live
  card shows no "View waterfall" that session (link appears on
  reopen from persisted meta turn_id).
- B9. wantDone retention: re-clicking the same waterfall deep link
  after plain navigation does not re-jump (scroll-once guard kept).
- B10. Unknown-session reverse switch: clicking "View in chat" for a
  session the home doesn't hold silently switches the agent to an
  empty thread (session.switch unconditional); no miss notice.
  Fix direction: distinguish missing-land vs landed in consume path.
- B11. Receipt total replaces the whole per-turn waterfall total when
  present, excluding delegated cost rows from the displayed total
  (pre-existing precedence; delegated rows still show priced_usd).
- B12. search_web ok semantics: only the exact "Web search failed"
  prefix reads ok=false; a blocked "No results — …" answer reads
  ok=true in gather tool events.

## Fixed in this pass (2026-12-11, user-selected batch B1+B2+B3)

- B1 fixed: buildTurn drops agent-stamped node_end echoes with no ms
  when a timed engine node_end for the same node exists in the turn.
  Evidence: RED pin (dup rows) → GREEN; live payload on the user's
  real trace t_b852910291bf7e6b now has exactly 1 delegate_agent row.
- B2 fixed: graphOf is segment-scoped — first graph_start opens the
  segment, only its matching graph_end closes it, node_starts counted
  only inside; later graphs in the same turn (tool-run gather after
  fail-open) no longer steal the headline. Live: t_f095fc2115368a53
  now headlines triage 4082ms with the triage path (was gather 11482ms).
- B3 fixed: .wf-fill.wf-node/.wf-agent/.wf-cost colour rules on
  chart tokens in style.css, pinned in test_waterfall_delegated.py.
- Suites: test_observability + test_orchestrator_peragent exit 0;
  uv pytest waterfall+design_system 39 passed. Binary rebuilt;
  pending only the user's restart visual pass.

## Fixed in this pass (content block B4+B5+B6)

- B4 fixed: sanitized worker tool events now carry a bounded output
  excerpt (1000 runes, UTF-8-boundary safe; gather success text, web
  text when ok, host execute/fetch bodies) so grounded_numbers has
  evidence on delegated turns; judge blanks the reply opener's own
  HH:MM clock when its minutes match the TS minutes (UTC ts vs local
  reply clock). The '24 horas' framing remains a genuine model claim
  and still counts against share by design.
- B5 fixed: briefWorkerState retries respond once after 1s when the
  first attempt recorded no usage and no tool events (transient
  provider error); nothing else retries.
- B6 fixed: BriefFailed channel (mirrors PluginFailed) books partial
  tool events + usage before the error line when a brief loop raises
  after spending; bare errors keep the single-line sequence.
- Evidence: RED→GREEN pins in test_turn_evals/test_worker_brief/
  test_gather/test_worker_gather/test_hostfns/test_plugin_workers;
  independent verifier PASS V1-V5; full make nim-test exit 0
  (2413 OK); binary rebuilt. Pending only the user's restart visual
  pass (a delegated briefing should now score grounded on numbers
  present in its tool excerpts) and commit on explicit request.

## B4 follow-up fixed (grounded false-fail, user decision)

- Sanitized excerpt cap raised 1000 → 4000 runes with an explicit
  `output_truncated` mark whenever the source exceeds the cap
  (preserved through re-sanitization and trace records).
- grounded_numbers returns n/a (not FAIL) when the check would fail
  while any source tool evidence is marked truncated; passes over
  truncated evidence still pass. Live cause: delegated turn scored
  13/17 missing 5.439 / 3.758 / 74 — figures deep inside gmail_read
  bodies beyond the old 1000-rune excerpt.
- Committed in slices 1e59152 (producers) and c5e2a39 (judge) with
  the content block; independent verification PASS.

## UX residuals batch (B8-B12) — fix plan chosen 2026-12-11

- B8: LoopResult gains turnId (set in respond from the meta snapshot,
  receipt-independent); donePayload precedence gains it before the
  receipt fallback. Live card always links; reopen unchanged.
- B9: observability plain navigation (no hash segment 3) also clears
  OBS.wantDone, mirroring main.js chatWantDone clearing.
- B10: consumeChatWant verifies the session exists in the dock's
  conversation list before switching; unknown session shows a
  one-line notice and does not move the agent.
- B11: buildTurn total = receipt total + counted delegated usd
  (agent/cost spans after precedence zeroing) when a receipt exists.
- B12: gather scan_web ok=false for the "No results" answer form as
  well as the failure prefix; failure excerpts stay absent.

## Fixed in this pass (UX residuals B8-B12)

- B8 fixed: LoopResult.turnId stamped in respond from the tracer
  snapshot (same value as meta.turn_id) and donePayload precedence
  gains it between live tracer and receipt — the live card links
  even when buildReceipt raises.
- B9 fixed (two layers): VIEWS.observability plain-nav clearing plus
  main.js clearObsWantIfPlain() on every render whose hash does not
  name an observability turn — a verifier catch: cross-page plain
  navigation previously left wantDone set and suppressed re-jumps.
- B10 fixed: consumeChatWant verifies the session against the dock
  menu's D.sessions via pure chatSessionKnown() before switching;
  unknown sessions leave the agent put and show a one-line notice
  (chatNotice, consumed once at the top of the chat log).
- B11 fixed: buildTurn receipt total = receipt total_usd + counted
  delegated usd (agent/cost spans after precedence zeroing).
- B12 fixed: scan_web ok=false for both search.nim no-results forms
  ("No results found", "No results —") as well as the failure prefix;
  failures still carry no excerpt.
- Evidence: RED→GREEN pins per item; first verifier round FAILed
  only V2/B9 cross-page retention — fixed in main.js and re-verified
  PASS; full make nim-test exit 0 (2420 OK); binary rebuilt.
  Pending: user's restart visual pass and commit on explicit request
  (proposed slices: turnId backend, receipt total, scan_web ok,
  deep-link guards, docs).

- Committed at the user's request ('commitea') in four slices:
  3273c49 (B8 turnId), 2afebd1 (B11 receipt total), 93b7a37 (B12
  scan_web ok), 940a178 (B9+B10 deep-link guards), then this docs
  commit. Tree clean; no push. Remaining open: B7 only.

## Fixed in this pass (B7 — idle recompute, 2026-12-11)

- B7 fixed: trace events are cached per file keyed by (size, write
  stamp) in `observability.cachedTraceEvents` (append-only
  producers make size exact); `dashboard.readTraceEvents` delegates
  to it, so one `/api/data` poll parses each changed file once
  instead of three times, and idle polls only stat. `ledgerRows`
  caches its parse the same way (one entry; a payload parsed
  `usage.jsonl` five-plus times). `buildTurns` output is cached
  keyed by home + provider/model/servers + the trace stamp —
  rebuilding every turn's steps/checks was ~1.5s of the ~2s warm
  observability payload on the live home. Test seams:
  `clearTraceCache`/`clearLedgerCache`, counters `traceParseCount`,
  `ledgerParseCount`, `buildTurnsCount`.
- Evidence: RED→GREEN pins (test_observability read-events cache
  and built-turns reuse; test_dashboard repeated-poll parse count).
  Independent verifier PASS V1-V5 after two FAIL→fix rounds on the
  stamp race: the trace stamp is sampled before reading events and
  re-checked at store time, so a mid-poll gateway append can no
  longer bind stale built turns to the new stamp. Full
  `make nim-test` exit 0 (2423 OK); binary rebuilt.
  Bench on a copy of the live home (18 trace files, 2384 events):
  cold readEvents 42ms → warm 0.2ms/call; observability payload
  warm 1.94s/call → 0.16s/call; statusPayload warm 57ms/poll with
  zero trace parses after the first poll.
- Residuals (declared, non-blocking): `turnSection` still rebuilds
  its turn dicts per poll (~38ms of the 57ms on the live home);
  summary/spend derivation is ~100ms of a warm payload;
  `events_since` (the WS-down 450ms path) still parses today's
  file per poll; a skill-file edit or newly learned price rides
  stale in built turns until the next trace write (display facts).
- Live-verified at the user's restart (~9 min monitor): idle CPU
  ceiling 0.5% (the 5s polls only), RSS pinned ~57MB — pre-fix was
  9-17% bursts every 15-45s with RSS oscillating 37-57MB; one
  13.5% sample at a turn completion (single rebuild after cache
  invalidation), then flat again.
- Committed at the user's request ('commitea'): ee6bb80 (B7
  caches), e4b2e16 (parallel `nimble test` compiles, same session's
  side fix: ~10 min -> 3m38s, 2423 OK), then this docs commit.
  No push. Remaining open: none from this list.
