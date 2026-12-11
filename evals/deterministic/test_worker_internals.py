"""DETERMINISTIC EVAL — the waterfall names a worker's tool calls (T3).

T3 forwards sanitized tool events out of workers ({tool, duration_ms,
ok} only — never args or output). The Nim tests pin the producer
lines; this file pins the drawing half by text, the way
``test_waterfall_delegated.py`` pins the other step kinds: the tool
branch of ``obsStepName`` in ``data/static/js/observe.js`` must draw
the stamping agent the Nim ``stepRow`` now carries, so a brief
worker's tool call reads as the brief worker's call.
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


def _tool_branch() -> str:
    body = JS[JS.index("function obsStepName(s){") : JS.index("const obsHot")]
    start = body.index('s.kind === "tool"')
    return body[start : body.index('s.kind === "consolidation"', start)]


def test_tool_branch_names_its_agent():
    branch = _tool_branch()
    assert "s.agent" in branch
    assert '<span class="obs-io">agent</span>' in branch


def test_tool_branch_keeps_args_and_output_behind_details():
    # The sanitized worker event carries neither, but a normal tool
    # row still shows them in its details — the T3 change is additive.
    branch = _tool_branch()
    assert "s.args" in branch
    assert "s.output" in branch
    assert "s.source" in branch
