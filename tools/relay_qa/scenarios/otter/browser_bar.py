"""OTTER-F1 (always there, the browser) and decision 3 (never over the bars a person taps): the otter at its rc-3
default (bottom right) in Relay's browser keeps clear of the browser's bottom chrome — the bar's ⧉ Tabs and ⋯ Menu
(QA, OTTE-002: their top 10 pt were under the otter and a tap there opened the agent's sheet) — and of the tab
overview's bottom bar, also after a card is swiped away and the browser under it is gone (BROW-069: «Готово» half
under the otter). Real taps: ⋯ and ⧉ at their top edge (where the otter sat) open the menu and the overview."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "browser"))
from _otter_common import H, OTTER, close_sheet, expect, otter, reset, to_root  # noqa: E402
from _common import open_tabs, two_tabs  # noqa: E402

META = {"id": "otter/browser-bar", "title": "In the browser the otter keeps clear of the bottom bar and the overview's bar",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F1"], "tags": ["otter", "browser", "regression"],
        "bugs": ["OTTE-002", "BROW-069"], "surfaces": [OTTER], "run_on": {"size": ["large", "small", "default"]}}


def overlap(a, b):
    """The area two frames share (pt²)."""
    w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
    h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
    return max(0.0, w) * max(0.0, h)


def clear_of(q, problems, ident, what):
    o = otter(q)
    found = q.find(id=ident)
    if not found:
        problems.append("%s is not on screen" % what)
        return None
    t = found[0]
    shared = overlap(o, t)
    q.log("otter %.0f,%.0f %.0fx%.0f vs %s %.0f,%.0f %.0fx%.0f: %.0f pt² shared" % (o.x, o.y, o.w, o.h, what, t.x, t.y, t.w, t.h, shared))
    if shared > 0.0:
        problems.append("the otter covers %s (%.0f..%.0f under the otter's bottom %.0f)" % (what, t.y, t.y + t.h, o.y + o.h))
    return t


def run(q):
    problems = []
    reset(q)
    to_root(q, "chats")
    H(q)
    q.flow_begin("OTTER-F1", "the browser: the otter is there and clear of its bottom chrome")
    two_tabs(q)          # DNS, then DHL on screen: a web page with Relay's bottom bar, and two tabs for the overview
    time.sleep(1.0)
    q.shot("browser-page")
    menu = clear_of(q, problems, "relay-browser-menu", "⋯ (Menu)")
    tabs = clear_of(q, problems, "relay-browser-tabs", "⧉ (Tabs)")
    clear_of(q, problems, "relay-browser-address", "the address capsule")
    if menu:
        q.tap_xy(menu.cx, menu.y + 4, "the top of the browser's ⋯ button")
        time.sleep(1.5)
        if q.find(id="relay-agent-sheet"):
            problems.append("a tap on the top of ⋯ opened the agent's sheet")
            q.shot("agent-sheet-instead-of-menu")
            close_sheet(q)
        else:
            q.shot("browser-menu")
            q.tap_xy(q.screen_w * 0.3, q.screen_h * 0.15, "outside the menu (closes it)")
            time.sleep(1.0)
    if tabs:
        q.tap_xy(tabs.cx, tabs.y + 4, "the top of the browser's ⧉ button")
        time.sleep(1.5)
        if q.find(id="relay-agent-sheet"):
            problems.append("a tap on the top of ⧉ opened the agent's sheet")
            close_sheet(q)
            open_tabs(q)
        elif not q.wait_for(id="relay-tab-overview", timeout=4):
            problems.append("a tap on the top of ⧉ did not open the tab overview")
            open_tabs(q)
    else:
        open_tabs(q)
    q.flow_begin("OTTER-F1", "the tab overview's bar, before and after a card is swiped away")
    clear_of(q, problems, "relay-tab-overview-done", "the overview's «Готово»")
    dns = q.find(("Видеокарты", "RTX 5070", "127.0.0.1"), type="Button")
    expect(q, bool(dns), "the DNS card is not in the overview")
    card = dns[0]
    left = card.cx > q.screen_w / 2
    room = (card.cx if left else q.screen_w - card.cx) - 4
    q.swipe("left" if left else "right", at=card, distance=room / q.screen_w, settle=2.0)
    q.shot("overview-after-card-swipe")
    done = clear_of(q, problems, "relay-tab-overview-done", "the overview's «Готово» after a card is closed")
    if done:
        q.tap_xy(done.cx, done.cy, "«Готово» (where the otter was)")
        time.sleep(1.2)
        if q.find(id="relay-tab-overview"):
            problems.append("a tap on «Готово» did not close the overview")
            q.tap(id="relay-tab-overview-done")
    q.flow_begin("OTTER-F1", "the start page's bar (a new tab)")
    open_tabs(q)
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=10)
    time.sleep(1.0)
    q.shot("start-page")
    clear_of(q, problems, "relay-browser-menu", "⋯ (Menu) on the start page")
    clear_of(q, problems, "relay-browser-tabs", "⧉ (Tabs) on the start page")
    # Out of the browser (its Back only walks the page history): ⋯ › «Закрыть».
    q.tap(id="relay-browser-menu")
    time.sleep(1.0)
    q.tap_text(q.L("Close", "Закрыть"), exact=True)
    time.sleep(1.5)
    expect(q, not problems, "; ".join(problems))
    to_root(q, "chats")
