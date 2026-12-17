"""OTTER-F1 (always there, the browser) and decision 3 (never over the bars a person taps): the otter at its rc-3
default (bottom right) on Relay's browser must keep clear of the browser's bottom bar — its ⧉ Tabs and ⋯ Menu
buttons are where a person's thumb goes. A tap on the top of the ⋯ button must open the browser's menu, not the
agent's sheet. (QA, black box; OTTE-002.)"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "browser"))
from _otter_common import H, OTTER, close_sheet, expect, otter, reset, to_root  # noqa: E402
from _common import open_browser  # noqa: E402

META = {"id": "otter/browser-bar", "title": "In the browser the otter keeps clear of the bottom bar's buttons",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F1"], "tags": ["otter", "regression"], "bugs": ["OTTE-002"],
        "surfaces": [OTTER], "run_on": {"size": ["large", "small", "default"]}}


def overlaps(a, b):
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    q.flow_begin("OTTER-F1", "the browser: the otter is there and clear of its bar")
    open_browser(q)
    time.sleep(1.0)
    o = otter(q)
    q.shot("browser-start")
    hits = []
    for ident in ("relay-browser-tabs", "relay-browser-menu", "relay-browser-address", "relay-browser-back"):
        found = q.find(id=ident)
        if found and overlaps(o, found[0]):
            hits.append("%s (%.0f..%.0f)" % (ident, found[0].y, found[0].y + found[0].h))
    q.log("otter %.0f,%.0f %.0fx%.0f; bar buttons under it: %s" % (o.x, o.y, o.w, o.h, hits or "none"))
    menu = q.see(id="relay-browser-menu", timeout=4)
    # The person taps the ⋯ button near its top edge (still the button: it is drawn there).
    q.tap_xy(menu.cx, menu.y + 5, "the top of the browser's ⋯ button")
    time.sleep(1.5)
    sheet = q.find(id="relay-agent-sheet")
    if sheet:
        q.shot("agent-sheet-instead-of-menu")
        close_sheet(q)
    expect(q, not sheet, "a tap on the browser's ⋯ button opened the agent's sheet (the otter covers it)")
    expect(q, not hits, "the otter covers the browser bar's %s" % ", ".join(hits))
    q.shot("browser-menu")
    q.back()
    time.sleep(1.0)
    to_root(q, "chats")
