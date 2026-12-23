# Status

**What is true right now.** Rewritten whole when it changes, never appended to
— a status file that grows is a changelog, and git already is one.

Read this before opening a PR or filing an issue: most of what is already
known-broken is below, and half of it already has a fix in flight.

**Last updated:** 2026-12-22

---

## Where the work happens now

Waku ships as one Nim binary, built from `nim/` with `nimble build` or
`make nim-build`. It carries the loop, memory, the gateways, MCP and the
dashboard, and it embeds the dashboard's files at compile time.

**`waku/`, the Python half, is frozen.** No new capability and no new behaviour
eval lands there, and new work goes to `nim/`. The folder stays for three
reasons. It is the parity oracle every phase of the Nim port was verified
against. `evals/deterministic/` still runs and guards this repository. And the
Nim port reads its own manifest: `nim/src/waku.nim` reads
`../waku.nimble` (that is `nim/waku.nimble`). Everything else the port needs is data, in `data/`: the
provider registry, and the dashboard assets it embeds. `hosted/` stays
Python, unchanged, with its own Elastic License 2.0.

---

## What works

The four pillars run: the loop, memory (semantic + episodic + procedural with
a retrieval gate), tools, and both eval tiers. `waku`, `waku dashboard`,
`waku voice`, `waku telegram`, `waku discord`, `waku brief` and
`waku connect google` all start. MCP servers can declare task tags in `mcp.json`,
so a turn carries only the tools its task names instead of every configured server.

**950 deterministic evals pass offline**, with no API key; 60 more are live
evals that skip without one. CI runs the offline tier on every PR along with
ruff, the skills validator, and a check that `.env.example` still matches the
integrations registry.

**0.1.8 is on PyPI and on GitHub Releases.** Pushing a `v*` tag publishes to
both, so the repo's "Latest" release always matches `pip install waku-agent`.

**The dashboard uses the Waku Memory design system**, and
`test_design_system.py` keeps it from drifting. See
[context/design-system.md](context/design-system.md). Live state reaches
the browser over a WebSocket push channel (`/api/ws`: trace events and
dirty ticks, served by the Nim dashboard loop) beside the SSE execution
streams; where the upgrade is refused — the gateway rig loop, a proxy, or
the hosted Python dashboard, which serves no upgrade — the client keeps
the 5s/450ms polling with `X-Waku-Background`.

**Mail is a capability, off until you ask for it.** `WAKU_GMAIL=1` adds
`gmail_search` and `gmail_read`; `gmail_send` drafts into `~/.waku/outbox/`
until the separate `WAKU_GMAIL_SEND` switch turns real delivery on.
`waku connect google` grants mail in its own `~/.waku/gmail-token.json`, so
revoking it leaves the calendar alone.

**Skills can compile to a plugin.** `skill_graph_propose` drafts the graph and
`skill_graph_approve` compiles it into `.waku/plugins/<name>.so`; a matching
turn runs it headless instead of the loop. The Memory tab proposes, approves and
forks skills home; a compiled skill skips streaming, the research reads and the MCP filter.

**Capability requests have local drafts, bounded duplicate checks and CLI and dashboard publication in Phase 3.** `capability_request` drafts one JSON file under `.waku/capability-requests/` and sends nothing on `draft`; `check` runs a read-only agent with only `github_read` (at most 8 reads and 5 `issue view` calls), searches open and closed issues in the stored target repository, and records a validated verdict and evidence in `checked`. `waku capability-request list`, `show`, `reject` and `check` inspect, reject or check local drafts, and the dashboard's `capability_check` action on `/api/session` runs the same check. `waku capability-request publish` previews the exact issue bytes and publishes only after an interactive confirmation, with explicit `--allow-unchecked` and `--allow-duplicate` overrides; `reconcile` and `resolve` recover a `publish_unknown` result. The local dashboard panel reads `capability_list` on `POST /api/session` and offers review, check, reject, dialog-confirmed publication with the same overrides, reconcile and manual resolve; hosted policy refuses `capability_publish`, `capability_reconcile` and `capability_resolve` while `capability_list`, `capability_check` and `capability_reject` stay allowed. The model still has only `draft` and `check`.

## Known broken

Nothing here is a surprise. If you hit one of these, the issue exists.

| What | Where | Fix in flight |
|---|---|---|
| The model picker offers OpenAI models that 404 on use | #137 | #178 |
| GPT-5.6 tool calls fail on Chat Completions | — | #146 |
| OpenCode Zen fails with a rate-limit error | #112 | #113 |
| Google Calendar sign-in has no bundled OAuth client, so `waku connect google` needs your own `~/.waku/credentials.json` | — | — |

**Providers are the recurring theme.** Three of the items above are one
provider or another, and there is no single place that says which providers
are known-good today. Until there is, treat the model picker as a list of
things that *might* work.

## What is deliberately not built

Not a framework, not multi-agent, not production — true of `waku/`, see
[architecture.md](architecture.md). [`hosted/`](../hosted/README.md) runs the stock
dashboard for many tenants on one Linux VM. Spec 001 group C does not exist yet:
nobody has written the tenant firewall rules in `deploy/firewall.sh`.

- **No Windows CI.** The Windows bugs so far (#140, #141, both fixed) were
  found by contributors, not by us. Every Windows claim in this repo is
  untested.
- **Live Google calls need a TLS-enabled build.** `make nim-build` builds with `-d:ssl -d:wakuTls`, so its binary can reach `https://` endpoints. A bare
  `nimble build` inside `nim/` has no TLS context and refuses every `https://` call before any byte goes out. `gmail.nim` (search/read/send behind
  `WAKU_GMAIL`/`WAKU_GMAIL_SEND`) and `google_calendar.nim` (`list_events` plus `create_event`'s Google sync behind `WAKU_GOOGLE_CALENDAR` after `waku connect google` grants the write scope) read and write their own `~/.waku/` token via `google_auth.nim`.

- **The judge evals are not in CI.** `make gate` runs deterministic evals at
  100% plus a judge threshold, and CI runs only the first half. The judge tier
  needs an API key, which CI does not have.
- **No provider smoke check.** Nothing verifies that a model in the picker
  resolves, which is why #137 reached a user.

## Open questions

1. **What hosted waku keeps after a tenant leaves.** The
   [README](../README.md#connect-waku-memory) states the first boundary plainly:
   this repository stores memory locally, and Waku Memory stores the memory a
   person shares across agents. [`hosted/`](../hosted/README.md) stores a tenant's
   memory in the tenant's own directory on the operator's VM. Spec 001 does not
   yet record what the operator keeps after a tenant leaves, and task C of
   spec 001 does not yet free the tenant's disk on deletion.

## Not in the repo

Deliberately absent, so nobody goes looking:

- Filming and demo notes — production material, not product documentation
- Session handoffs — this file replaces them
- Plans and specs — they belong with the work, not in `docs/`
