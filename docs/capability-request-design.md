# Capability requests — design proposal

Status: Phase 1 approved by the user on 2026-12-22. Implementation is limited to the local draft store, the draft tool and skill, and the inspection CLI. Phases 2 and 3 each need the preceding phase and a separate maintainer go-ahead.
Scope: Waku records missing capabilities as local drafts, checks GitHub for equivalent requests with a read-only agent, and publishes an issue only through an interactive CLI action or a local dashboard action.

## 1. Problem

A person asks Waku to “play my Spotify focus playlist.” The available tools cannot control Spotify in this example. Waku can explain the limitation, but Waku cannot turn the blocked goal into a structured request that a maintainer can review.

The existing `github_read` tool refuses `issue create`, and `gitlab_read` also refuses writes. Those guarantees keep arbitrary model output away from public repositories. A capability request still needs a safe path from a conversation to a reviewable artifact.

An automatic issue for every failure would create a different problem. A missing API token, a denied permission, a temporary network failure, and an absent tool need different responses. Automatic publication could also expose private conversation content or create duplicate requests after retries.

## 2. Decision

Waku will separate local drafting, remote duplicate analysis, and external publication.

| Phase | What the person gets | What leaves the machine |
|---|---|---|
| 1. Local drafts | A `capability_request` tool, a bundled skill, a JSON draft under `.waku/`, and CLI commands that inspect or reject the draft. | Phase 1 sends nothing and needs no GitHub credentials. |
| 2. Duplicate checks | A read-only agent that compares the draft with open and closed GitHub issues and records its evidence. | Phase 2 sends bounded search queries and issue-read requests to the selected repository. |
| 3. Human publication | An interactive CLI command and a local dashboard action that publish the exact reviewed issue and record its URL. | Phase 3 creates one public issue only after a human action. |

The default destination is `ShenSeanChen/waku-agent`. A person can select another `owner/name` repository before publication. A target change invalidates earlier duplicate evidence because equivalence in one repository does not prove equivalence in another repository.

The model can call `capability_request` with `draft` or `check`. The model never receives a publication action. The CLI and dashboard call a shared publisher outside the model tool registry.

## 3. Footprint ladder

A skill alone cannot enforce atomic writes, stable fingerprints, state transitions, or idempotent retries. A CLI alone gives a person the necessary commands, but it does not give the model a typed draft contract during a conversation. The existing message outbox cannot represent duplicate evidence, publication recovery, or immutable published artifacts.

One tagged core tool therefore earns its place. Waku registers `capability_request` whenever the local capability is available and assigns it the `capability` task tag so the existing per-turn filter can omit it from unrelated turns. The draft action needs no token and no network. A future publication switch must never remove or disable the local draft action.

The implementation adds no default dependency. The GitHub adapter uses the signed-in `gh` CLI, and the local store uses Nim's standard library plus the existing atomic-write helper.

## 4. Functional contract

### 4.1 The skill recognizes a requestable gap

The bundled `skills/capability-request/SKILL.md` instructs the model to distinguish an absent capability from an execution failure.

- An explicit feature request needs no failed tool call.
- An implicit request needs a concrete user goal and either a blocked attempt or a visible absence in the model's available tools.
- The skill does not create a request for a transient error, missing configuration, denied permission, unsupported unsafe action, or uncertain model knowledge.
- The skill asks one focused question when the goal or expected outcome is unclear.
- The skill tells the model which draft fields can become public and forbids credentials, tokens, private memory, and unrelated personal data in those fields.

The draft records the attempted tools and the reported gap. Waku does not claim that the tool independently proved the absence of every possible capability.

### 4.2 One tool owns drafts and checks

`capability_request` accepts these arguments.

| Argument | Contract |
|---|---|
| `action` | Phase 1 accepts `draft`; Phase 2 adds `check`. No other action exists. |
| `request_id` | A revision or check names an existing draft. A new draft leaves this argument empty. |
| `title` | The public issue title contains 1–120 UTF-8 bytes and no newline. |
| `goal` | The public body states what the person wants Waku to accomplish. |
| `missing_capability` | The public body names the absent behavior instead of prescribing a particular implementation. |
| `expected_outcome` | The public body describes an observable result that would satisfy the person. |
| `attempted_tools` | The public body lists at most eight attempted tools and their relevant outcomes. |
| `acceptance_criteria` | The public body lists at most eight testable requirements. |
| `footprint_rung` | The public body records the model's suggested ladder rung without presenting that suggestion as a maintainer decision. |
| `target_repo` | An explicit request value wins, `WAKU_GH_REPO` supplies the configured override, and `ShenSeanChen/waku-agent` supplies the fallback. The value uses the existing `owner/name` validator. |

The tool generates `issue_body` deterministically from those fields. The body follows `.github/ISSUE_TEMPLATE/feature_request.md`, marks unanswered questions as “Not provided,” and includes an HTML comment with the stable request ID:

```html
<!-- waku-capability-request: cr_01J... -->
```

The generated public body has an 8,000-byte UTF-8 limit. The tool rejects invalid or oversized input before it writes anything. The tool never copies a conversation transcript, environment value, memory record, or file content into a draft automatically.

### 4.3 One JSON file is the source of truth

Waku stores each request in `.waku/capability-requests/<request-id>.json` through the existing atomic-write helper. The CLI and dashboard render Markdown from `issue_body`; they do not maintain a second editable copy.

Each JSON document stores `schema_version`, `request_id`, `fingerprint`, `state`, every public argument, `issue_body`, `target_repo`, `created_at`, `updated_at`, `dedupe`, and `publication`. Waku keeps rejected and published documents for audit and idempotency. This feature adds no deletion command.

The fingerprint hashes the normalized target repository, goal, and missing capability. Normalization trims surrounding whitespace, collapses internal whitespace, and folds ASCII case. An identical call returns the existing request without changing its content or timestamps. A changed goal or missing capability creates a different fingerprint.

A revision names its `request_id`. Waku permits model revisions only in `draft` or `checked`, and a revision changes the state to `draft`. An exact repeat of a rejected request returns the rejected artifact without recreating it. A published request returns its recorded issue URL without another write.

| State | What the state permits |
|---|---|
| `draft` | The model can revise or check the request. A person can reject it or publish it with the applicable unchecked override. |
| `checked` | The request stores duplicate evidence against a hash of its public content and target. A person can reject it or publish it with the override that its verdict requires. |
| `rejected` | The request remains readable, and publication refuses it. |
| `publish_unknown` | The request rejects edits and publication retries until a person reconciles the ambiguous external result. |
| `published` | The request remains readable, and another publication call returns the recorded URL without creating an issue. |

Filesystem failures return an honest error and leave no partial artifact. The implementation catches both `IOError` and `OSError` at this boundary.

### 4.4 Phase 1 provides CLI inspection and rejection

Waku adds these commands:

```text
waku capability-request list
waku capability-request show <request-id>
waku capability-request reject <request-id>
```

`list` prints the ID, state, title, target, and any published URL. `show` prints the complete JSON metadata and rendered issue body. `reject` records a human rejection without deleting the document. An unknown ID returns a nonzero exit code and changes no files or counters.

### 4.5 Phase 2 adds bounded semantic duplicate checks

`github_read` gains one additive read command, `issue search`. The command accepts a query, a closed-set state selector (`open`, `closed`, or `all`), a repository, and a limit from 1 to 50. Existing `issue list` behavior remains unchanged. Search results include the issue number, title, state, URL, and update time; `issue view` supplies the full body for selected candidates. Neither command accepts an arbitrary GitHub flag or a write operation.

The check action runs one read-only agent with a scoped registry that contains `github_read` and no draft-write or publication tool. One check permits at most eight read calls, including at most five `issue view` calls. Search queries use the capability and public goal rather than private conversation context. Existing traces record the model and tool calls.

A person can request the same check through `waku capability-request check <request-id>` or the local dashboard. Both surfaces print or display the resulting verdict and evidence without publishing anything.

The agent returns structured JSON with one verdict and evidence:

| Verdict | What the verdict means |
|---|---|
| `duplicate` | A candidate requests the same user goal and missing capability in the same target repository. |
| `related` | A candidate overlaps with the request but has a different goal, scope, or expected outcome. |
| `new` | Completed searches found no equivalent request. |
| `unknown` | Missing evidence, incomplete searches, or ambiguous candidates prevent a supportable conclusion. |

Every cited candidate includes its number, URL, open/closed state, title, and comparison reason. A closed issue counts as evidence rather than an automatic rejection or an automatic duplicate. The agent never closes, comments on, or creates an issue.

Waku validates the JSON before it stores the verdict. A malformed response or a failed read leaves the request in `draft` and returns an honest unavailable result. A valid `unknown` verdict enters `checked` with its evidence. The agent itself cannot mutate the draft; the caller applies the validated result.

A content or target change invalidates the stored content hash and returns the request to `draft`. A `duplicate` verdict does not reject the request automatically. The person decides whether to reject it, keep it as a local draft, or publish it with an explicit duplicate override.

### 4.6 Phase 3 keeps publication behind two human surfaces

The CLI and dashboard use the same publication service and the same eligibility rules.

| Request evidence | What publication requires |
|---|---|
| `checked` with `new` or `related` | The person reviews the evidence and confirms publication. |
| `checked` with `duplicate` | The person selects the explicit duplicate override and confirms publication. |
| `draft`, or `checked` with `unknown` | The person selects the explicit unchecked override and confirms publication. |
| `rejected` | Publication refuses the request. |
| `publish_unknown` | Publication refuses the request until reconciliation finishes. |
| `published` | Publication returns the existing URL without starting `gh`. |

`waku capability-request publish <request-id>` prints the full target repository, title, body, and duplicate evidence before it asks for confirmation. The command requires an interactive affirmative answer. Non-interactive input and a `--yes` bypass do not exist.

The CLI accepts `--repo owner/name`, `--allow-unchecked`, and `--allow-duplicate`. A repository override updates the draft and invalidates earlier checks before the preview. The person must then run a fresh check or explicitly accept an unchecked publication.

The local dashboard presents the same full preview and evidence. Its publication button opens a confirmation view that names the target repository and shows the exact issue bytes. Equivalent controls handle unchecked and duplicate overrides. The hosted gateway refuses publication and manual publication recovery; it never exposes local `gh` credentials to a tenant.

The selected UX direction uses `design/capability-request/01-guided-review.html` as the dashboard base and `design/capability-request/02-conversation-journey.html` as the conversation-led explanation inside chat. `03-cli-workbench.html` remains the CLI reference. This selection guides Phase 3 without authorizing it.

### 4.7 The publisher handles uncertain results without blind retries

After human confirmation, the publisher validates the frozen request again and invokes `gh` directly without a shell:

```text
gh issue create --repo <owner/name> --title <title> --body-file <private-temp-file>
```

The adapter accepts no labels, assignees, arbitrary flags, or extra commands. It uses the existing timeout discipline and stores no GitHub token. Validation failures before process execution leave the request unchanged.

A successful response must contain the new issue URL. The publisher records the URL, issue number, timestamp, target, content hash, and whether the CLI or dashboard supplied the human action. A later publication attempt returns that URL without creating another issue.

A timeout, a missing success URL, or any failure after the external request may have started moves the request to `publish_unknown`. Waku does not claim success and does not retry automatically.

`waku capability-request reconcile <request-id>` searches the target repository for the hidden request ID. Exactly one matching issue records its URL and moves the request to `published`. Zero or multiple matches leave the request in `publish_unknown` and report the evidence. After inspecting GitHub, a person can use `waku capability-request resolve <request-id> --url <issue-url>` to record the real result or `--not-created` to return the request to `draft`. The dashboard offers the same manual resolution. Every manual resolution records the person's supplied evidence.

## 5. Security and privacy

| Risk | Guard |
|---|---|
| Prompt injection causes a public issue | The model registry contains no publication action, and only an interactive CLI or local dashboard action can start the publisher. |
| A request exposes private content | Structured fields replace automatic transcript inclusion, and both human surfaces show the exact public bytes before publication. Waku does not claim that automatic redaction can prove safety. |
| A retry creates a duplicate | Local fingerprints prevent repeated drafts, the hidden request ID supports remote reconciliation, and `publish_unknown` blocks blind retries. |
| A request reaches the wrong repository | The publisher validates `owner/name`, displays the exact target, and invalidates duplicate evidence after a target change. |
| A model reuses the write path | The read-only agent receives no write tools, and `github_read` keeps its closed read-only command set. |
| A tenant reaches local GitHub credentials | Hosted policy refuses publication and manual recovery actions. |
| A filesystem error loses the draft | Atomic writes prevent partial JSON documents, and tool errors report that Waku saved nothing. |

## 6. Alternatives

Automatic publication after a capability failure would remove human review from an irreversible external effect. This proposal rejects that behavior.

Adding `issue create` to `github_read` would contradict the tool's name, description, and existing refusal tests. This proposal keeps reads and writes in separate modules.

A model-callable publication tool with a visible confirmation token would let the model reproduce the token. This proposal uses human-only CLI and dashboard entry points instead.

A skill-only implementation would reduce prompt cost, but Markdown instructions cannot enforce the storage and recovery invariants. This proposal keeps the skill for recognition and guidance and uses one tool for deterministic behavior.

GitLab publication would need a second authenticated write adapter and duplicate-search contract. This proposal defers GitLab support rather than broadening the first rollout.

## 7. Non-goals

- Waku does not modify its own code, open pull requests, or implement requested capabilities in this feature.
- Waku does not comment on, close, label, assign, or otherwise triage existing issues.
- Waku does not prove that no existing tool can satisfy a request.
- Waku does not provide GitLab duplicate checks or GitLab publication in these phases.
- Waku does not provide hosted publication or a generic confirmation framework for other tools.
- Waku does not delete capability-request documents or guarantee automatic secret detection.

## 8. Deterministic eval

Every behavior arrives with a failing test before its implementation. Tests use temporary homes, injected process and network seams, and scripted agent responses. No test needs a GitHub token or a live model.

### Phase 1

1. A draft writes the expected JSON and issue body, returns its real path, and never calls the network seam.
2. Registry tests prove that the draft action exists without GitHub credentials and that no publication action exists.
3. Identical drafts preserve the ID, content, and timestamps; revisions invalidate checks; rejected and published requests refuse model revisions.
4. Invalid titles, repositories, oversized bodies, unknown IDs, and unwritable directories return exact errors without changing stored data or counters.
5. CLI tests pin stdout, stderr, and exit codes for list, show, reject, and invalid input.
6. Skill-trigger tests cover explicit requests and blocked capabilities, plus near-misses for configuration errors, transient failures, and everyday conversation.

### Phase 2

7. `issue search` includes open and closed issues within its limit, preserves existing `issue list` behavior, and refuses every write command before process execution.
8. Scripted agents produce each verdict, and schema validation stores only complete evidence with the matching content hash.
9. Read failures and malformed agent output leave the request unchecked and never make it publication-ready without an override.
10. Registry tests prove that the duplicate-analysis agent receives no write or publication tool.
11. Content and target changes invalidate earlier evidence.

### Phase 3

12. CLI and dashboard tests prove that cancellation, non-interactive input, missing overrides, and hosted policy refusals do not start `gh` or mutate publication state.
13. Publisher tests pin the exact argument vector, including titles that begin with hyphens and bodies that resemble command-line options.
14. A scripted success stores the issue URL and makes a repeated publication return that URL without another process call.
15. A timeout or malformed success response enters `publish_unknown`; reconciliation accepts exactly one matching marker and refuses ambiguous evidence.
16. Manual resolution records the supplied URL or not-created assertion before any later retry.
17. Browser verification covers the full dashboard preview, both overrides, cancellation, confirmation, and recovery.

## 9. Documentation affected by implementation

Each applicable phase updates `docs/architecture.md`, `docs/status.md`, `docs/commands.md`, `docs/integrations.md`, and `nim/README.md` in the same work unit as its behavior. Configuration changes regenerate `.env.example`; this contract currently reuses `WAKU_GH_TOOL`, `WAKU_GH_REPO`, and `gh` authentication and adds no environment variable.

Dashboard work updates route contract tests and `hosted/core/policy.py`. Skill work updates `evals/deterministic/test_skill_triggers.py` and the tracked-skill inventory. `docs/README.md` indexes this proposal with the other system design records.

## 10. Rollout

1. **T1:** Approve and index this contract.
2. **T2–T3:** Land the local store, draft tool, skill, and inspection CLI with deterministic tests.
3. **T4:** Land bounded issue search and read-only duplicate checks as a separate reviewed work unit.
4. **T5:** Land the shared publisher and interactive CLI with independent verification of the external-write boundary.
5. **T6:** Land local dashboard publication and hosted refusal with independent verification and browser evidence.
6. **T7:** Run the complete offline suites, validate skills and docs, and record any unavailable checks honestly.

`odd/tasks/capability-request.md` carries the requirement-to-task links and the evidence log.

## 11. Acceptance criteria

- A person can create and inspect a useful local request without configuring GitHub.
- Repeated model calls cannot create duplicate local drafts or repeated public issues.
- A read-only agent can distinguish duplicate, related, new, and unknown results using open and closed issues.
- Neither the chat model nor the duplicate-analysis agent can invoke the publisher.
- The CLI and dashboard both show the exact repository, title, body, and duplicate evidence before publication.
- A target or content change invalidates earlier duplicate evidence.
- An ambiguous publication result blocks automatic retries until a person reconciles it.
- Hosted policy refuses external publication and manual recovery.

## 12. Decision needed

A maintainer needs to approve this contract and authorize Phase 1, or request changes before implementation starts. Later phases remain separate implementation decisions even though this contract defines their expected behavior.
