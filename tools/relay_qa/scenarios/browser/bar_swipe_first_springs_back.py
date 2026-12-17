"""A swipe right on the first tab has nowhere to go: the bar springs back and nothing changes.

Spec flow UI4-F3 (docs/relay-browser-ui-v4.md): DNS is the first tab (shown through the overview) → swipe the capsule to
the right → still sees DNS → still true: ⧉ lists the same tabs. Telegram's swipe back from the screen's edge along the bar still closes the browser.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_tabs, own_tabs, swipe_bar, two_tabs  # noqa: E402

META = {
    "id": "browser/bar-swipe-first-springs-back",
    "title": "Swipe right on the first tab springs back",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F3"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser"],
    "bugs": [],
    "surfaces": ["relay-browser-", "relay-tab-"],
}


def run(q):
    q.flow_begin("UI4-F3", "two tabs; DNS on screen; swipe right")
    two_tabs(q)
    q.step("Swipe right once: DNS (the tab before DHL)")
    swipe_bar(q, "right")
    q.see("RTX 5070", ocr="only", timeout=10)
    before = own_tabs(q)
    q.step("Swipe right on DNS, the first tab: nothing before it")
    swipe_bar(q, "right")
    q.see("RTX 5070", ocr="only", timeout=6)
    q.see(id="relay-browser-address", timeout=4)
    q.shot("first-tab-after-swipe")
    after = own_tabs(q)
    q.expect_delta(before, after, "relay-tab-card-yours", 0, "a swipe with no tab before changes nothing")
    q.step("Telegram's swipe back from the screen's left edge, along the bar, still works (it closes the browser)")
    bar_y = q.wait_for(id="relay-browser-address", timeout=4)[0].cy
    q.swipe("right", at=(3, bar_y), distance=0.7, settle=2.0)
    q.not_see(id="relay-browser-address", timeout=6)
    q.shot("edge-swipe-back")
