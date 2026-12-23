# Google Calendar write sync in Nim (issue #1, slice 2)

Port Python's `sync_to_google_calendar` to the Nim binary: with
`WAKU_GOOGLE_CALENDAR=1`, a locally created event also gets inserted into
the configured Google calendar (`WAKU_GOOGLE_CALENDAR_ID`, default
`primary`) with attendee notifications suppressed. Default remains
local-only. Slice 1 (capability-draft-partial-sync) stays as is for the
sync-disabled path.

Slice boundary: slice 2 = c406753 (write sync) + c86df3e (texts) + the
.env.example regeneration commit; the branch also carries the earlier
capability-request phases since origin/main.

## Specs

- S1: Given a chat request to create and sync an event to a named non-primary Google calendar with sync enabled and a write-consented token, the event is inserted into that calendar and the reply confirms the sync only on a confirmed insert. The user chooses the destination per request: create_event accepts an optional `calendar` argument carrying the user's words (a calendar name such as the user's work calendar label, "primary", or a raw calendar ID), resolved against the signed-in calendar list; with no argument the destination is WAKU_GOOGLE_CALENDAR_ID. sendUpdates=none always
- S2: With sync disabled (default), create_event behavior is unchanged from slice 1: local-only result carrying the local-only marker, and the partial-sync guard can still draft a capability request
- S3: On sync failure (no token, 403 insufficient scope, network/API error), the local event is kept, the reply says Google Calendar sync FAILED with the reason, never claims sync, and creates no capability draft for the failure
- S4: `waku connect google` requests the calendar write scope (https://www.googleapis.com/auth/calendar.events) alongside the existing read scopes; pre-existing read-only tokens fail honestly with reconnect guidance until re-consented
- S5: Settings mirror the Python half: WAKU_GOOGLE_CALENDAR in 1/true/yes enables sync; WAKU_GOOGLE_CALENDAR_ID unset or blank means "primary"
- S6: Shared texts flip back to truthful-both-halves (integrations row, roadmap, README/docs): creating/updating Google events works in both halves, gated by the flag and write consent in Nim
- S7: Control case: asking for today's events creates no event in Google and no draft

## Tasks

- T1 (S4, S5) — Settings fields + env parsing in config.nim; write scope in connect.nim consent and messages; google insert helper in google_calendar.nim (URL, event body with attendees/notes, local-offset datetimes). Route: delegated writer. Commit: c406753.
- T2 (S1-S3) — create_event sync branches in calendar.nim (off: slice-1 local-only string; on+success: Python also-added sentence, no marker; on+failure: FAILED sentence, no marker) wired through registry.nim from Settings + existing fetch/clock seams. Route: delegated writer. Commit: c406753.
- T3 (S1-S7) — Deterministic tests first (RED): config env, insert URL/body with stub fetch, calendar branches, connect scopes, registry wiring through public execute, loop guard no-marker cases, integrations row/golden. Route: delegated writer with T1-T2. Commit: c406753 + c86df3e.
- T4 (S1, S7) — Rebuild, user re-consents Google write scope in browser, live acceptance in the real account with an evidently-named test event in the configured calendar, verified by list_events; control case creates nothing. Route: parent + user browser step. Commit: n/a (evidence in Log).
- T5 (S6) — Docs flipped truthful (roadmap, nim/README, docs/integrations.md, docs/status.md, headers); user regenerates .env.example (safety-blocked for agents); full nim-test; independent verification; commits; issue #1 update comment. Route: parent. Commit: c406753 + c86df3e + env-regen commit (evidence L7-L8).

Risk: item 1 (writes events into the user's real Google calendar), item 2 (expands the OAuth grant to a write-capable scope; stored in the same token files), item 3 (connect consent contract and shared integrations text change for existing users; existing read-only tokens keep failing inserts with 403 until re-consent).

## Log

- L1 (2026-12-23): "vamos ahora con el slice 2"
- L2 (2026-12-23): Slice 1 landed and verified (9728cb2 texts, 0a740e5 trigger, 221aa7a doc record); issue jdelgadoalfonso/waku-agent#1 stays open for this slice. Live probes A/B pass (exactly one draft each), control C none.
- L3 (2026-12-23): Explorer map — Python scope calendar.events (waku/tools/calendar.py:31), body builder :187-215, insert :385-388 sendUpdates=none, success/failure strings :390s; Nim Settings pattern config.nim:216-245; registry already carries settings+googleCalendarFetch+clock (registry.nim:109-132); accessToken (google_auth.nim:228-247) does not enforce granted scopes, so old tokens fail at insert with 403; guard marker must stay absent from success and failure strings.
- L4 (2026-12-23): Design decisions — write scope added unconditionally to the calendar consent (the connect flow is the Google feature setup; existing users re-consent once); sync failure string follows Python wording plus reconnect guidance inside the failure detail; .env.example regeneration stays with the user (safety policy), as in slice 1.
- L5 (2026-12-23): "acuerdate que quiero que el usuario pueda decirle al agente que calendario quiere editar" — per-request calendar choice added to S1 before live acceptance; resolution by name/primary/ID happens inside the sync helper against calendarList, so the model never needs raw calendar IDs. A not-found choice is an honest FAILED sentence naming the available calendar labels, with no insert attempted.
- L6 (2026-12-23): Independent verification NOT YET (safe to commit/push withheld): high defect — event UTC offset derived from nowUnix instead of the event date (Madrid July event pinned +01:00, correct is +02:00); medium — nil-transport/network/list failures lack reconnect guidance; partial calendar-list failure can report a false definitive not-found; shared text claims update capability neither half implements; low — docs/integrations.md still says list_events reads only primary in places, and detail truncation is byte-based not UTF-8-safe. Live acceptance itself passed (alias path; read-back shows the test event under Google [Primary], no spurious draft). Fixes delegated before any push/PR.
- L7 (2026-12-23): Corrections landed (worker): event-date DST offsets with two-step lookup, reconnect guidance on transport/list failures, inconclusive partial-list resolution, read+create wording, docs fixes, UTF-8-safe truncation. Re-verification PASS on all six defects and S1-S7 (277 focused checks OK); safe to commit/push/PR after .env.example regeneration. Full nim-test green; live acceptance passed pre-fix on the December alias path (winter offset unaffected by the DST fix).
- L8 (2026-12-23): Commits c406753 (sync) and c86df3e (texts) on feat/capability-request-phase1. The regenerated .env.example (read+create wording) still needs its final staging/commit by the user-side path before push.
