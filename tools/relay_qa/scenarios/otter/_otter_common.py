"""Shared steps for the floating otter (docs/relay-otter.md). Files starting with _ are not scenarios.

The person's actions are real input: taps on the window (`relay-otter`), drags and flings of it (`q.drag`), long
presses, the menu's rows (by their text, OCR: Telegram's context menu has no identifiers). The debug remote's
`otter do=…` is SETUP only: a known corner before a flow, a forced mood for the per-state screenshots, `reset` after.
Positions are asserted on the accessibility tree's frames (what a person sees: the window above the tab bar's
agent button, above the composer, above the keyboard).
"""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "agent-control"))
from _ac_common import BOT, expect, open_chat, screen, setting, ui  # noqa: E402,F401
from _qa_common import (H, close_sheet, composer, settings_page, tab, to_root)  # noqa: E402,F401

OTTER = "relay-otter"


def otter(q, timeout=6.0):
    """The window as the tree has it (fails when it is not on screen)."""
    return q.see(id=OTTER, timeout=timeout)


def otter_or_none(q):
    found = q.find(id=OTTER)
    return found[0] if found else None


def otter_state(q):
    """The window's own account (SETUP-logged: read only, for the log and the per-state screenshots)."""
    return q.setup("otter", do="state").get("extra") or {}


def reset(q):
    """Top right, untucked, 1×, on, mood from the agent (SETUP)."""
    q.setup("otter", do="reset")
    time.sleep(0.8)


def place(q, corner, tucked=False):
    q.setup("otter", do="place", corner=corner, tucked="1" if tucked else "0")
    time.sleep(0.8)


def force_mood(q, mood):
    q.setup("otter", do="mood", mood=mood)
    time.sleep(0.6)


def agent_button(q):
    """The round agent button left of the tab bar (the tab bar itself is not in the tree; the button sits on it)."""
    return q.see(id="relay-agent-entry-tabbar", timeout=5)


def expect_above(q, upper, lower, what):
    """`upper`'s bottom is not below `lower`'s top (2 pt of tree rounding allowed)."""
    q.log("%s: otter %.0f..%.0f, %s top %.0f" % (what, upper.y, upper.y + upper.h, what, lower.y))
    expect(q, upper.y + upper.h <= lower.y + 2, "the otter (bottom %.0f) covers the %s (top %.0f)" % (upper.y + upper.h, what, lower.y))


def drag_to(q, x, y, why, duration=1.4):
    """A slow drag of the window's centre to a point (lands in that quarter's corner)."""
    o = otter(q)
    q.drag(o.cx, o.cy, x, y, why, duration=duration)
    time.sleep(0.6)
    return otter(q)


def mood_of(q):
    o = otter(q)
    return (o.value or "").split(" ")[0]


def wait_mood(q, mood, timeout=8.0):
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        o = otter_or_none(q)
        last = (o.value or "") if o else "(none)"
        if last.split(" ")[0] == mood:
            return True
        time.sleep(0.4)
    q.log("mood is %r, wanted %r" % (last, mood))
    return False


def menu_open(q):
    """A long press on the window: Telegram's context menu with the three rows."""
    o = otter(q)
    q.long_press(id=OTTER, hold=0.9)
    found = q.wait_for(q.L("Hide Otter", "Скрыть выдру"), ocr="only", timeout=5)
    expect(q, bool(found), "no context menu after a long press on the otter")
    return o
