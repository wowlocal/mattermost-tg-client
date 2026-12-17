"""A swipe left on the last tab's address bar opens a new tab (Safari): a start page beside the others.

Spec flow UI4-F2 (docs/relay-browser-ui-v4.md): DHL is the last tab → swipe the capsule to the left → sees a start
page → still true: ⧉ lists exactly one tab more; DHL is still listed. A second swipe left on the empty new tab does not
stack another one (the bar springs back).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_tabs, own_tabs, swipe_bar, two_tabs  # noqa: E402

META = {
    "id": "browser/bar-swipe-last-new-tab",
    "title": "Swipe left on the last tab: a new tab",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F2"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser"],
    "bugs": [],
    "surfaces": ["relay-browser-", "relay-tab-"],
}


def run(q):
    q.flow_begin("UI4-F2", "DHL is the last tab; swipe the bar left")
    two_tabs(q)
    before = own_tabs(q)
    q.step("Swipe the address capsule to the left")
    swipe_bar(q, "left")
    q.see(id="relay-browser-start-page", timeout=10)
    q.shot("new-tab-after-swipe")
    middle = own_tabs(q)
    q.expect_delta(before, middle, "relay-tab-card-yours", +1, "the swipe past the last tab adds exactly one tab")
    q.step("Swipe left again on the empty new tab: no second empty tab")
    swipe_bar(q, "left")
    q.see(id="relay-browser-start-page", timeout=6)
    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(middle, after, "relay-tab-card-yours", 0, "an empty new tab does not stack another one")
    q.see(("DHL", "localhost"), type="Button", ocr=False)
    q.shot("overview-after-new-tab")
    q.tap(id="relay-tab-overview-done")
