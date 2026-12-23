---
name: capability-request
description: Capability request: feature request, missing capability, missing tool, add support, Waku lacks, blocked goals, draft request, Google Calendar sync.
---

# Capability requests

Use this skill when a person asks for a capability Waku does not have, or
when a concrete user goal is blocked by a tool that is visibly absent from
the available tools.

## When to draft

- An explicit feature request needs no failed tool call. Examples: "add
  support for Spotify playlists", "I want a feature that exports notes as
  PDF".
- An implicit request needs a concrete user goal plus either a blocked
  attempt or a visible absence in the available tools.
- A tool result that leaves the requested external effect unmet (for example,
  `create_event` saving only locally when the user asked to sync the event to
  Google Calendar) requires a draft, not only prose. Call `capability_request`
  with `action: "draft"` exactly once from the blocked request before
  answering, and say plainly what stayed local.
- Ask one focused question first when the goal or the expected outcome is
  unclear. Do not guess.

Do not create a request for a transient failure, missing configuration, a
denied permission, an unsafe action Waku should refuse, or uncertainty in
your own knowledge. Explain that failure and what would fix it instead.

## How to draft

Call `capability_request` with `action: "draft"` and the public fields:

- `title`: 1-120 UTF-8 bytes, no newline.
- `goal`: what the person wants Waku to accomplish.
- `missing_capability`: the absent behavior, not a prescribed implementation.
- `expected_outcome`: an observable result that would satisfy the person.
- `attempted_tools`: at most eight tools and their relevant outcomes.
- `acceptance_criteria`: at most eight testable requirements.
- `footprint_rung`: your suggested ladder rung, marked as a suggestion.
- `target_repo`: `owner/name`; omit it to use the configured repository or
  the `ShenSeanChen/waku-agent` default.

To revise an existing local draft, pass its `request_id` with the updated
fields. Only a `draft` or `checked` request can be revised.

## Public fields and limits

Every field above can become public in the generated issue body. Never put
credentials, tokens, API keys, private memory, real calendar identifiers,
email addresses, or unrelated personal data in any field. Do not copy a
conversation transcript or file contents into a draft automatically.

Report the gap from what the tool returned. Waku does not claim that one
failed attempt proves no possible capability exists.

## Phase 2 boundary

`capability_request` writes a local JSON draft under
`.waku/capability-requests/`; `action: "draft"` needs no GitHub credentials
and makes no network call. `action: "check"` requires the GitHub tool
(`WAKU_GH_TOOL=1`) and a configured model; it runs a bounded read-only
duplicate analyst that searches open and closed GitHub issues through
`github_read` and records a verdict (`duplicate`, `related`, `new` or
`unknown`) with its evidence. When either dependency is missing, the check
reports that it is unavailable and changes nothing. There is no publication
action in the model's tools: nothing is published, and a person decides later
whether to inspect, reject or publish a draft. A person can inspect local
drafts with `waku capability-request list` and
`waku capability-request show <request-id>`, check one with
`waku capability-request check <request-id>`, and reject one with
`waku capability-request reject <request-id>`. A person can publish a
reviewed request through the CLI with `waku capability-request publish
<request-id>`, and reconcile or resolve an uncertain result with `reconcile`
and `resolve`. Tell the person the draft path and that nothing was published.
