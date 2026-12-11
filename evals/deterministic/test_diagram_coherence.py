"""DETERMINISTIC EVAL — the dashboard's two diagrams tell the same story.

The Architecture SVG used to draw Gateway -> Working memory -> LOOP ->
Reply with no classify/triage step at all, while a delegated turn's
card said GRAPH · FULL · DELEGATE_AGENT and the Graph Workflows panel
split only quick/full — delegated turns vanished from both the
figures and the denominator. The architecture chart now begins at the
triage front door (classify branches to quick_reply / delegate_agent /
full_agent, the retrieval gate inside the full path only), and the
graph stats carry a third, additive `delegated` count that the panels
draw as a three-way split over quick+full+delegated.

There is no browser in CI (static/README.md — on purpose), so this is
a text-level guard: it pins the wiring a browser would otherwise be
needed to see, in the same style as test_chat_agents_row.py.
"""

from __future__ import annotations

from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
JS = ROOT / "data" / "static" / "js"
DIAGRAM = (JS / "diagram.js").read_text(encoding="utf-8")
GRAPH = (JS / "graph.js").read_text(encoding="utf-8")
RENDER = (JS / "render.js").read_text(encoding="utf-8")
VIEWS = (JS / "views.js").read_text(encoding="utf-8")


def test_architecture_diagram_draws_the_triage_front_door():
    low = DIAGRAM.lower()
    assert "triage" in low
    assert "classify" in low
    for branch in ("quick_reply", "delegate_agent", "full_agent"):
        assert branch in DIAGRAM, branch


def test_retrieval_gate_reads_as_full_path_only():
    # The gate's dashed feed stays, but its label must scope it to the
    # full_agent (loop) path — quick replies never wake it.
    assert "only if needed" in DIAGRAM
    assert "full_agent path" in DIAGRAM


def test_graph_panel_splits_three_ways_over_all_turns():
    # Older cached payloads have no `delegated` key: read it as 0.
    assert "g.stats.delegated || 0" in GRAPH
    assert "g.stats.quick + g.stats.full + delegated" in GRAPH
    for label in ('"Quick"', '"Full"', '"Delegated"'):
        assert label in GRAPH, label
    # Honest copy: a delegated turn went to a subagent, not the loop.
    assert "subagent" in GRAPH


def test_split_figures_bar_gains_a_third_segment():
    # quick = chart-1, full = chart-3 (both pre-existing); delegated
    # takes chart-2, the ramp step between them.
    assert "var(--chart-2)" in RENDER


def test_graph_view_line_counts_delegated_turns():
    assert "g.stats.delegated || 0" in VIEWS
    assert "quick /" in VIEWS
    assert "delegated" in VIEWS
