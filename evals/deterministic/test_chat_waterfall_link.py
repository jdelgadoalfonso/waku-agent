"""DETERMINISTIC EVAL — the chat card links to its turn in the waterfall.

A turn's chat card and its Observability waterfall were two pictures of
the same run with no door between them. The `turn_id` was already in the
stored meta (via the receipt) and in the receipt itself, but `histItem`
never copied it, the live `done` frame carried it only inside the
receipt, and `#observability/turns/<turn_id>` routed nowhere in
particular (main.js reads two hash segments; the third was dropped).

There is no browser in CI (static/README.md — on purpose), so this is a
text-level guard: it pins the wiring (the meta copy with its receipt
fallback, the one gated link funnel on the completed card, the embed
guard, observe.js reading segment 3 and jumping exactly once) that a
browser would otherwise be needed to see, in the style of
`test_chat_agents_row.py`.
"""

from __future__ import annotations

from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RENDER = (ROOT / "data" / "static" / "js" / "render.js").read_text(encoding="utf-8")
OBSERVE = (ROOT / "data" / "static" / "js" / "observe.js").read_text(encoding="utf-8")


def _between(src: str, start: str, end: str) -> str:
    i = src.index(start)
    return src[i:src.index(end, i)]


def test_hist_item_copies_turn_id_with_receipt_fallback():
    # Stored meta carries turn_id itself since the initial literal; rows
    # written by the receipt mutation alone fall back to the receipt's.
    assert 'turn_id:m.meta.turn_id || (m.meta.receipt||{}).turn_id || ""' in RENDER


def test_chat_card_draws_one_gated_waterfall_link():
    block = _between(RENDER, "const waterfallLink", "const chatTurnCard")
    assert 'uiLink("View waterfall"' in block
    assert '"#observability/turns/" +' in block
    assert "encodeURIComponent(turnId)" in block
    # live cards arrive via donePayload's top-level turn_id, reopened
    # ones via histItem; either may fall back to the receipt's id — one
    # funnel, so the card can never draw the link twice.
    assert 't.turn_id || (t.receipt || {}).turn_id || ""' in block
    # empty id (slash doors, pre-link rows) or the embed surface (no
    # Observability tab to open) draws nothing.
    assert 'document.body.classList.contains("embed")' in block
    assert "${waterfallLink(t)}" in RENDER


def test_observe_reads_hash_segment_three():
    # main.js parses only view/sub; observe.js reads the turn id itself.
    assert "function obsHashTurn" in OBSERVE
    assert 'split("/")[2]' in OBSERVE
    assert "OBS.want" in OBSERVE


def test_observe_jumps_once_to_the_wanted_turn():
    block = _between(OBSERVE, "function obsWantTurn", "function obsTurns")
    # consumes the want: opens the turn by its sanitized key, remembers
    # the id it jumped to so the 5s poll never re-scrolls or reopens a
    # turn the reader closed, and derives the DOM id from obsRowId —
    # never from the raw turn_id.
    assert "OBS.open.add(key)" in block
    assert 'OBS.miss = ""' in block  # a stale first payload cannot strand the notice
    assert "OBS.wantDone" in block
    assert 'obsRowId(key, "turn")' in block
    assert 'scrollIntoView({block: "center"})' in block


def test_turn_rows_carry_the_derived_anchor_id():
    assert 'obsRowId(key, "turn")' in OBSERVE


def test_beyond_the_newest_fifty_says_so_in_one_line():
    # The turns payload is the newest 50 regardless of window: an older
    # turn is absent, and the page says that instead of staying silent.
    assert "50 most recent turns" in OBSERVE
    assert "OBS.miss" in OBSERVE
