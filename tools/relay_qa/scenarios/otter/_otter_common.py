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
import _qa_common  # noqa: E402
from _qa_common import (H, close_sheet, composer, tab)  # noqa: E402,F401
import json  # noqa: E402

OTTER = "relay-otter"


def screen_state(q):
    raw = (q.setup("agent-control", do="state").get("extra") or {}).get("screen") or "{}"
    try:
        return json.loads(raw) if isinstance(raw, str) else raw
    except ValueError:
        return {}


def screen(q):
    """This device's own screen (the debug remote's agent-control state, SETUP-logged read). The person `agentctl` is
    signed in on several lanes (iPhone, iPad, the Android emulator): the bot's `ui_screen` goes to whichever of them is
    active, so it cannot say where this device is."""
    raw = (q.setup("agent-control", do="state").get("extra") or {}).get("screen") or "{}"
    try:
        out = json.loads(raw) if isinstance(raw, str) else raw
    except ValueError:
        out = {}
    return out.get("screen") or {}


def to_root(q, which="chats"):
    """Back to a tab's root by real input (as agent control's helper, reading this device's own screen)."""
    H(q)
    want = "chats" if which == "chats" else "settings"
    if q.screen_w > 700:
        # iPad split view: the tab's root is the left column whatever the right one shows (a chat, a Settings page),
        # so the tab is what counts (rc-3 UX review: always-there and sheet-collapse waited for the right column).
        for _ in range(4):
            st = screen_state(q)
            if (st.get("screen") or {}).get("kind") == "agent_sheet":
                close_sheet(q)
                continue
            if st.get("tab") == want:
                return
            tab(q, "Chats", "Чаты") if want == "chats" else tab(q, "Settings", "Настройки")
        expect(q, screen_state(q).get("tab") == want, "could not get to the %s tab (iPad)" % which)
        return
    for _ in range(6):
        s = screen(q)
        k = s.get("kind")
        if k == "agent_sheet":
            close_sheet(q)
            continue
        if k == "chats" or (k == "settings" and s.get("page") == "settings"):
            break
        q.back()
        time.sleep(0.9)
    want = "chats" if which == "chats" else "settings"

    def there():
        s = screen(q)
        if s.get("kind") == want and (want == "chats" or s.get("page") == "settings"):
            return True
        # iPad split view: the tab's root is the master column; the detail column may keep a chat open.
        master = (screen_state(q).get("split") or {}).get("master") or {}
        return q.screen_w > 700 and master.get("kind") == want

    if not there():
        tab(q, "Chats", "Чаты") if want == "chats" else tab(q, "Settings", "Настройки")
        time.sleep(1.0)
    expect(q, there(), "could not get to the %s tab's root (%r)" % (which, screen(q).get("kind")))


def settings_page(q, row_en, row_ru):
    """A Settings row on the Settings tab's root, by real taps."""
    to_root(q, "settings")
    H(q)
    label = q.L(row_en, row_ru)
    for _ in range(3):
        found = [e for e in q.find(label, exact=True) if 120 < e.cy < q.screen_h - 160]
        if found:
            q.tap(label, exact=True, below=120, above=q.screen_h - 160)
            time.sleep(1.5)
            return
        # iPad: Settings is the left column; a swipe at the screen's centre lands on the empty detail column and
        # scrolls nothing (the 11-inch iPad has Оформление below the fold, the 13-inch one did not).
        q.swipe("up", at=(0.18, 0.6) if q.screen_w >= 700 else None, distance=0.3)
        time.sleep(0.8)
    q.fail("no Settings row %r" % label)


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
    """The default corner (rc-3: bottom right), untucked, 1×, on, mood from the agent (SETUP)."""
    q.setup("otter", do="reset")
    time.sleep(0.8)


def place(q, corner, tucked=False):
    q.setup("otter", do="place", corner=corner, tucked="1" if tucked else "0")
    time.sleep(0.8)


def force_mood(q, mood):
    q.setup("otter", do="mood", mood=mood)
    time.sleep(0.6)


def agent_button(q):
    """The tab bar's height reference: the Apps circle right of the bar (rc-4: the round agent button left of it shows
    only while the otter is off; the two circles share the bar's top)."""
    return q.see(id="relay-tabbar-accessory", timeout=5)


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
