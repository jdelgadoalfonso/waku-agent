# Triage agents routing

This page explains how Waku routes a message through triage to a worker. Triage always decides: every door (CLI, dashboard, gateways) binds the same triage turn, and no environment variable switches it on or off. It uses `gather` as the running example.

## Triage is bound on every door

Gateway → Triage → `full_agent` / `quick_reply` / `delegate_agent`, always. The CLI binds the triage turn at startup and re-binds it every turn; the dashboard binds it when the shared agent is built and re-binds it per chat turn; each gateway re-binds it per message. A binder failure anywhere leaves the seam nil, so the turn fails open to the plain loop. There is no kill switch and no per-source selector: a door can no longer be forced to run one whole graph for every message. The explicit slash commands (`/triage`, `/gather`) still run a named workflow from the chat box — that is a command, not a mode.

## The offer is the runnable inventory

Triage offers `quick` and `full` plus every worker that can actually run headless: builtins (`gather`, `brief`) and every installed plugin with a loaded, worker-eligible manifest (`plugin:<name>`). No enrollment step names them. `brief` has a worker but no graph topology, so it never appears in the inventory; the roster folds the builtin workers in, which is what keeps `brief` offered. A route is offered only when a delegate backs it, and the same list is both the model's answer domain and the labels the graph builds, so the two can never diverge.

`quick` and `full` never name workers. Triage reserves both labels for its own paths and drops them from the roster. Unknown names never reach the gate because the roster is rebuilt from the live inventory at every bind.

Handing work to a worker stays conservative: only an explicit digest, briefing, or report request routes to `gather` or `brief`. Memory questions and identity questions route to `full` because a worker holds no conversation memory. The same split applies to plugins: an installed eligible plugin is one triage route among the roster, chosen per message by the small model.

## Triage uses the small model

Triage makes two small-model calls without tools. `classifyMessage` sends the message and the allowed routes with `max_tokens: 600` and parses a JSON route. `quickReply` sends the calendar and the message with `max_tokens: 600` and returns the fast reply. Both calls use the configured small model. Both calls record `llm` events with kinds `triage` and `quick`.

Waku resolves the small model in this order. `WAKU_SMALL_MODEL` wins when it names a model. The provider row supplies `small_model` when the override is empty. The provider comes from `WAKU_PROVIDER` with `anthropic` as the default. The full path uses `WAKU_MODEL` through `runFullTurn`.

A broken classification fails open to `full`. Missing JSON, an unknown label, or a call error routes the message to the plain loop and records the reason. The failure costs latency and never removes capability.

## Traces record the decision

Waku appends every turn to `.waku/traces/<date>.jsonl`. The file records `turn_start`, the `llm` events for kinds `triage` and `quick`, the `gate` decision, the `route` with its reason, any `delegation` and `worker_done` or `worker_error` events, and `turn_end`. Each row shares the turn `turn_id`.

Waku appends token counts to `.waku/usage.jsonl`. The ledger keeps one row per model call with provider, model, kind, input tokens, and output tokens. The file never wipes. The dashboard prices rows into dollars.

The dashboard surfaces the same rows. The Loop view groups one turn into gate, model calls, tools, graph route, receipt, and reply. The Observability view aggregates turns, spend, tools, and per-agent rows with route, cost, process id, and state. The chat stream announces delegation and completion events while the turn runs.
