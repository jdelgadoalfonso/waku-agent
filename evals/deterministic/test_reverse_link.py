"""DETERMINISTIC EVAL — the waterfall links back to the chat turn.

The forward door (chat card -> waterfall, turn_id) shipped earlier. This
is its return: a waterfall turn head links to `#chat/<session>/<turn_id>`
(the session stamped on turn_start by the tracer, carried through
buildTurn as session_id-or-null), main.js parses that route, opens the
thread in SWITCH mode (openConversation — the dashboard agent moves to
that thread, exactly like the Gateway inbox; user decision, spec Log L4),
and scrolls the one completed card once. Old traces (session_id null)
draw no link: an honest absence, like a turn with no id.

There is no browser in CI (static/README.md — on purpose), so this is a
text-level guard: it pins the wiring (the gated uiLink beside `where`,
the #chat parse with its consume-once stash keyed by session+turn, the
openConversation switch before the one scroll, the turn_id-derived card
anchor, and the embed surface staying inert) that a browser would
otherwise be needed to see, in the style of test_chat_waterfall_link.py.
The two pure derivations (hash parse, anchor id) are also exercised
under node in manual validation; the parser/anchor sanitizing is pinned
here as text.
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
OBSERVE = (ROOT / "data" / "static" / "js" / "observe.js").read_text(encoding="utf-8")
MAIN = (ROOT / "data" / "static" / "js" / "main.js").read_text(encoding="utf-8")
RENDER = (ROOT / "data" / "static" / "js" / "render.js").read_text(encoding="utf-8")
EMBED = (ROOT / "data" / "static" / "js" / "embed.js").read_text(encoding="utf-8")


def _between(src: str, start: str, end: str) -> str:
    i = src.index(start)
    return src[i:src.index(end, i)]


# (a) The waterfall head draws the gated link beside `where`.

def test_turn_head_links_to_chat_only_with_session_and_turn():
    block = _between(OBSERVE, "function obsTurnHead", "function obsAgents")
    # both halves of the address must be present: a session without a
    # turn (or the reverse) cannot name one card in one thread.
    assert "t.session_id && t.turn_id" in block
    assert 'uiLink("View in chat"' in block
    assert '"#chat/" + encodeURIComponent(t.session_id)' in block
    assert '+ "/" + encodeURIComponent(t.turn_id)' in block
    # beside `where`, inside the .wf-meta line — not a new row of its own.
    assert 'class="wf-meta"' in block
    assert "${chatLink ?" in block


# (b) main.js parses #chat/<session>/<turn_id> and consumes it once.

def test_main_parses_chat_hash_segments_itself():
    # main.js reads only view/sub for routing; segments 3+ are dropped
    # there (the obsHashTurn precedent), so the deep route is read here
    # from the raw hash, both halves decoded.
    block = _between(MAIN, "function chatHashWant", "async function consumeChatWant")
    assert 'seg[0] !== "chat"' in block
    assert "decodeURIComponent" in block
    # the consume-once key is the pair, never one half alone.
    assert "JSON.stringify([session, turn])" in block


def test_main_stashes_the_want_and_consumes_it_once():
    block = _between(MAIN, "async function consumeChatWant", "function render()")
    # stash, then the wantDone-style guard: the same session+turn never
    # re-switches or re-scrolls on a 5s poll repaint or a repeat render.
    assert "chatWant = want" in block
    assert "chatWantDone === want.key" in block
    assert "chatWantRunning === want.key" in block
    # plain navigation without #chat clears the stash (and the done key,
    # so coming back to the same link is a fresh jump).
    assert "chatWant = null" in block
    assert 'chatWantDone = ""' in block
    # render() is the one caller: hashchange and the first refresh both
    # land there, and no other path opens a thread behind its back.
    render_block = _between(MAIN, "function render()", "let lastFetch")
    assert "consumeChatWant()" in render_block


# (d) The consume path SWITCHES the thread, then scrolls — in that order.

def test_consume_switches_the_thread_then_scrolls_once():
    block = _between(MAIN, "async function consumeChatWant", "function render()")
    assert "await openConversation(want.session)" in block
    # switch semantics (Log L4), never the read-only history door.
    assert "loadThreadInto" not in block
    assert '"history"' not in block
    # the scroll is after the open resolves (the thread load has
    # repainted syncChatLogs by then), on the derived anchor, once.
    assert 'scrollIntoView({block: "center"})' in block
    assert block.index("await openConversation(want.session)") < block.index("scrollIntoView")


# (c) A completed card carries its turn_id-derived anchor.

def test_completed_cards_carry_a_sanitized_turn_anchor():
    block = _between(RENDER, "function chatTurnAnchorId", "function syncChatLogs")
    # derived, then sanitized to the id alphabet — never the raw turn_id
    # interpolated into an attribute (turn ids are t_<hex> in practice,
    # but the derivation does not trust that).
    assert '"chat-turn-" +' in block
    assert "[^A-Za-z0-9_-]" in block
    assert 'id="chat-turn-${' not in RENDER
    # the wrap is on the completed card only, keyed the same way the
    # forward waterfall link keys it (top-level turn_id, receipt fallback).
    assert 'chatTurnAnchorId(m.turn_id || (m.receipt || {}).turn_id || "")' in block
    assert '<div id="${id}">${html}</div>' in block
    assert "wrapCompletedTurn(m, chatTurnCard(m))" in block
    # pending/streaming and historical cards keep their branches: the
    # deep link targets a completed historical turn, and a wanted turn
    # that is still pending simply has no anchor to scroll to (no-op).
    assert "m.pending ? streamingCard(m)" in block
    assert "m.historical ? historicalCard(m)" in block


# (f) B9: plain observability navigation also clears wantDone, mirroring
# main.js's chatWantDone clearing, so re-clicking the same deep link jumps
# again; while the hash still names the turn, wantDone suppresses re-jumps.


def test_observability_plain_navigation_clears_want_done():
    block = _between(OBSERVE, "VIEWS.observability = function", "function obsJumpRelease")
    stash = block[block.index("const wanted = obsHashTurn();"):]
    # the wanted branch still stashes; the plain-navigation else clears
    # want, miss AND wantDone (the B9 retention fix).
    assert 'if (wanted){ if (OBS.miss !== wanted) OBS.miss = ""; OBS.want = wanted; }' in stash
    else_branch = stash[stash.index("else {"):]
    assert 'OBS.wantDone = ""' in else_branch
    assert 'OBS.want = ""' in else_branch
    assert 'OBS.miss = ""' in else_branch


# (g) B10: an unknown session never switches the agent; it shows a notice.


def test_consume_guards_the_switch_on_a_known_session():
    block = _between(MAIN, "async function consumeChatWant", "function render()")
    # the guard reads the dock menu's own list (D.sessions, as dock.js's
    # toggleSessMenu renders it) and runs before any switch.
    assert "chatSessionKnown((D && D.sessions) || [], want.session)" in block
    assert block.index("chatSessionKnown") < block.index(
        "await openConversation(want.session)"
    )
    # unknown: no switch attempt on this path, running state cleared, a
    # one-line notice stashed for the chat log, and an early return so no
    # scroll is attempted either.
    guard = block[: block.index("await openConversation(want.session)")]
    assert "chatNotice" in guard
    assert "not found" in guard
    assert 'chatWantRunning = ""' in guard
    assert "return" in guard


def test_chat_session_known_is_a_pure_predicate_over_the_sessions_list():
    block = _between(MAIN, "function chatSessionKnown", "async function consumeChatWant")
    assert "function chatSessionKnown(sessions, id)" in block
    # pure: no DOM, no fetch, no switch inside the predicate.
    assert "document" not in block
    assert "fetch" not in block
    assert "openConversation" not in block
    assert ".some(" in block


@pytest.mark.skipif(shutil.which("node") is None, reason="node not installed")
def test_chat_session_known_under_node():
    fn = _between(MAIN, "function chatSessionKnown", "async function consumeChatWant")
    script = fn + """
const sessions = [{id: "s-1"}, {id: "s-2"}];
process.stdout.write(JSON.stringify([
  chatSessionKnown(sessions, "s-1"),
  chatSessionKnown(sessions, "s-unknown"),
  chatSessionKnown([], "s-1"),
  chatSessionKnown(null, "s-1"),
  chatSessionKnown(undefined, "s-1"),
  chatSessionKnown(["s-1"], "s-1"),
  chatSessionKnown(sessions, ""),
]));
"""
    out = subprocess.run(
        [shutil.which("node"), "-e", script],
        capture_output=True, text=True, check=True,
    ).stdout
    assert json.loads(out) == [True, False, False, False, False, True, False]


def test_chat_notice_renders_once_at_the_top_of_the_chat_log():
    block = _between(RENDER, "function renderChatLog", "function syncChatLogs")
    # consumed on display: copied out, cleared, then drawn at the top —
    # ahead of both the empty-thread placeholder and the cards.
    assert "chatNotice" in block
    assert 'chatNotice = ""' in block
    assert block.index("chatNotice") < block.index("CHAT.map")
    assert "esc(" in block


# (e) The embed surface stays inert.

def test_embed_draws_no_reverse_link_and_parses_no_chat_route():
    # the waterfall head's own guard, mirroring waterfallLink in render.js.
    block = _between(OBSERVE, "function obsTurnHead", "function obsAgents")
    assert 'document.body.classList.contains("embed")' in block
    # embed.html loads embed.js in place of main.js (and never observe.js):
    # the #chat parser living in main.js is inert there by construction.
    assert "chatHashWant" not in EMBED
    assert "consumeChatWant" not in EMBED
    assert '"#chat/"' not in EMBED


def test_plain_navigation_anywhere_rearms_the_waterfall_jump():
    # B9 follow-up (verifier catch): wantDone also clears from
    # main.js render() whenever the hash does not name an
    # observability turn, so leaving to another view and re-clicking
    # the same card link jumps again; while segment 3 remains, the
    # guard keeps polls from re-scrolling.
    assert "function clearObsWantIfPlain" in MAIN
    assert 'OBS.wantDone = ""' in MAIN
    assert "clearObsWantIfPlain()" in MAIN.split("function render()", 1)[1]
