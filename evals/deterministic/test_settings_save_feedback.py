"""DETERMINISTIC EVAL — each Settings card reports its own save, in place.

The Settings view renders two cards (Experimental tools, Graph workflows),
each with its own Save button. Both buttons used to call one saveSettings()
that wrote its "switching…"/"Saved." feedback into a single hardcoded
span (#set-msg) that lived in the TOP card — so clicking "Save & switch"
below announced "Saved." next to the unrelated button above. The same call
also posted both selects every time, silently saving the other card's
toggle too.

The server already treats an absent field as "don't touch"
(dashboard applySettings), so each button now posts only its own field and
writes feedback to its own span. There is no browser in CI (static/README.md
— on purpose), so this is a text-level guard: it pins the wiring (span ids,
per-button payloads, parameterised feedback target) that a browser would
otherwise be needed to see.
"""

from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VIEWS = (ROOT / "data" / "static" / "js" / "views.js").read_text(encoding="utf-8")
MODELS = (ROOT / "data" / "static" / "js" / "models.js").read_text(encoding="utf-8")


def _save_onclicks() -> list[str]:
    # views.js builds buttons via uiButton(..., {onclick: "saveSettings(...)"})
    return re.findall(r'onclick: "(saveSettings\([^"]*\))"', VIEWS)


def test_each_settings_card_has_its_own_status_span():
    assert 'id="set-exp-msg"' in VIEWS
    assert 'id="set-graph-msg"' in VIEWS
    # The old shared span is gone: one hardcoded target caused the bug.
    assert 'id="set-msg"' not in VIEWS


def test_each_button_targets_its_own_span_and_field():
    onclicks = _save_onclicks()
    assert len(onclicks) == 2
    top, bottom = onclicks
    assert "'set-exp-msg'" in top and "experimental" in top
    assert "graph_workflows" not in top
    assert "'set-graph-msg'" in bottom and "graph_workflows" in bottom


def test_save_settings_writes_to_the_passed_span():
    assert 'getElementById("set-msg")' not in MODELS
    assert "async function saveSettings(msgId" in MODELS
    assert "getElementById(msgId)" in MODELS
