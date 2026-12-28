"""A swipe right on the bottom address bar shows the tab before this one (Safari, Chrome, Firefox).

Spec flow UI4-F1 (docs/relay-browser-ui-v4.md): two tabs, DHL on screen → swipe the address capsule to the right →
sees the DNS page → still true: ⧉ lists the same two tabs (nothing opened or closed); DHL is still a tab.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_tabs, own_tabs, swipe_bar, two_tabs  # noqa: E402

META = {
    "start_at_chats": True,
    "id": "browser/bar-swipe-previous-tab",
    "title": "Swipe right on the address bar: the tab before",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F1"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser", "smoke"],
    "bugs": [],
    "surfaces": ["relay-browser-", "relay-tab-"],
}


def run(q):
    q.flow_begin("UI4-F1", "two tabs; swipe the bar right on DHL")
    two_tabs(q)
    before = own_tabs(q)
    q.shot("dhl-before-swipe")
    q.step("Swipe the address capsule to the right")
    swipe_bar(q, "right")
    q.see("RTX 5070", ocr="only", timeout=10)
    q.see(id="relay-browser-address", timeout=4)
    q.shot("dns-after-swipe")
    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", 0, "a swipe switches tabs; it opens or closes none")
    q.see(("DHL", "localhost"), type="Button", ocr=False)
    q.shot("overview-both-tabs")
    q.tap(id="relay-tab-overview-done")
