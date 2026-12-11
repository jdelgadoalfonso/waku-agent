"""DETERMINISTIC EVAL — the chat card shows the real route and its subagents.

A delegated turn used to draw as a plain "graph · full": the backend
flattened every non-quick route target to "full", the stream's
`done.agents` arrived but render.js never drew it, and the stored turn
meta kept only quick/full — so a reopened thread could not say which
agent had answered, by which route, or what it cost. The raw target now
rides next to quick/full (legacy consumers unchanged), one agents row
is drawn per delegation live and after reload, and the live stream
folds delegation/worker/cost events into those rows as they happen.

There is no browser in CI (static/README.md — on purpose), so this is a
text-level guard: it pins the wiring (target on the graph chip, the
agents row on both cards, the stream branches, the meta passthrough)
that a browser would otherwise be needed to see.
"""

from __future__ import annotations

from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RENDER = (ROOT / "data" / "static" / "js" / "render.js").read_text(encoding="utf-8")


def test_graph_chip_carries_the_raw_target_except_the_plain_ones():
    assert "t.graph.target" in RENDER
    # quick_reply/full_agent are already said by quick/full; the suffix
    # exists for targets like delegate_agent.
    assert '"quick_reply", "full_agent"' in RENDER


def test_agents_row_is_drawn_on_both_cards():
    assert "const agentsRow" in RENDER
    assert "${agentsRow(t)}" in RENDER        # completed card (done/meta)
    assert "${agentsRow(m, true)}" in RENDER  # streaming card (live)


def test_stream_folds_delegation_events_into_pending_agents():
    assert "target: ev.target" in RENDER  # route branch keeps the target
    for kind in (
        'ev.kind === "delegation"',
        'ev.kind === "worker_done" || ev.kind === "worker_error"',
        'ev.kind === "delegation_error"',
        'ev.kind === "cost" && ev.agent',
    ):
        assert kind in RENDER, kind


def test_reopened_thread_passes_the_persisted_agents():
    assert "agents:m.meta.agents" in RENDER


def test_reopened_thread_passes_the_persisted_node_timings():
    # histItem folds meta.nodes (visit order, last visit per node wins)
    # into the {name: {status, ms}} map nodesRow already draws live.
    assert "m.meta.nodes" in RENDER
    assert 'nodes[n.node] = {status: n.error ? "error" : "done", ms: n.ms}' in RENDER
