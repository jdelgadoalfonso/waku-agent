"""DETERMINISTIC EVAL — the waterfall draws delegated turns (T2).

The Nim observability tests pin the rows a delegated turn builds
(node_end, delegation, worker_done/worker_error/delegation_error and
agent cost, with the delegated dollars counted exactly once). CI has
no browser, so this file pins the other half by text: ``obsStepName``
in ``data/static/js/observe.js`` must name every new step kind, mark
its failures, and still degrade an unknown kind to a readable row
instead of crashing the page.
"""

from __future__ import annotations

import pathlib

JS = (
    pathlib.Path(__file__).resolve().parents[2]
    / "data"
    / "static"
    / "js"
    / "observe.js"
).read_text(encoding="utf-8")


def _step_name_body() -> str:
    start = JS.index("function obsStepName(s){")
    end = JS.index("const obsHot", start)
    return JS[start:end]


def _branch(kind: str, until: str) -> str:
    body = _step_name_body()
    start = body.index(f's.kind === "{kind}"')
    return body[start : body.index(until, start)]


def test_every_delegated_step_kind_has_a_name_branch():
    body = _step_name_body()
    for kind in (
        "node_end",
        "delegation",
        "worker_done",
        "worker_error",
        "delegation_error",
        "cost",
    ):
        assert f's.kind === "{kind}"' in body, f"obsStepName never names {kind}"


def test_node_branch_names_the_node_and_marks_its_error():
    branch = _branch("node_end", 's.kind === "delegation"')
    assert "s.node" in branch
    assert "s.agent" in branch
    assert 'uiBadge("error", "bad")' in branch
    assert "s.error" in branch


def test_delegation_branch_names_the_agent_and_its_detail():
    branch = _branch("delegation", 's.kind === "worker_done"')
    assert "delegated to" in branch
    assert "s.agent" in branch
    # the detail carries the route and the reason (built by stepRow)
    assert "s.detail" in branch
    assert "s.route" in branch


def test_worker_branch_names_the_agent_its_path_and_its_error():
    body = _step_name_body()
    start = body.index('s.kind === "worker_done"')
    branch = body[start : body.index('s.kind === "cost"', start)]
    assert "s.agent" in branch
    assert 'uiBadge("error", "bad")' in branch
    assert "s.path" in branch
    assert "s.error" in branch


def test_cost_branch_names_the_agent_and_explains_a_covered_charge():
    branch = _branch("cost", "s.detail || s.kind")
    assert "s.agent" in branch
    # a cost row the completion superseded keeps its priced dollars in
    # the details, so the counted $0 never reads as a free call
    assert "s.priced_usd" in branch
    assert "covered by the worker completion" in branch


def test_an_unknown_kind_still_degrades_to_a_readable_row():
    body = _step_name_body()
    # the generic else stays last: detail first, then the kind itself
    assert body.index('esc(s.detail || s.kind || "")') > body.index(
        's.kind === "cost"'
    )


def test_the_story_line_renders_a_delegation_part_generically():
    # No per-part JS is needed: obsTurnHead already joins each story
    # part's text, so the Nim-built "delegated to <agent>" part draws.
    head = JS[JS.index("function obsTurnHead") : JS.index("function obsAgents")]
    assert "(t.story || [])" in head
    assert "p.text" in head
    assert "delegated to <code>" in _step_name_body()


def test_new_spans_have_chart_token_fills():
    # node/agent/cost rows used to fall back to the default fill;
    # each span now has its own rule on the chart token ramp.
    css = (
        pathlib.Path(__file__).resolve().parents[2]
        / "data"
        / "static"
        / "style.css"
    ).read_text(encoding="utf-8")
    for span in ("node", "agent", "cost"):
        rule = f".wf-fill.wf-{span}"
        assert rule in css
        assert "var(--chart-" in css[css.index(rule):]
