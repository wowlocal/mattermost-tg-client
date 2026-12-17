"""A swipe up on the bottom bar opens the tab overview (Safari); «Готово» brings the same page back.

Spec flow UI4-F4 (docs/relay-browser-ui-v4.md): a page is open → swipe up from the address capsule → sees the overview
→ «Готово» → the same page → still true: the overview listed the same tabs as ⧉ does; nothing opened or closed.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import own_tabs, two_tabs  # noqa: E402

META = {
    "id": "browser/bar-swipe-up-overview",
    "title": "Swipe up on the bar opens the tab overview",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F4"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser", "smoke"],
    "bugs": [],
    "surfaces": ["relay-browser-", "relay-tab-"],
}


def run(q):
    q.flow_begin("UI4-F4", "a page; swipe up on the bar")
    two_tabs(q)
    before = own_tabs(q)
    q.step("Swipe up from the address capsule")
    address = q.wait_for(id="relay-browser-address", timeout=6)
    q.check(bool(address), "the address capsule is on screen")
    q.swipe("up", at=address[0], distance=0.2, settle=1.5)
    q.see(id="relay-tab-overview", timeout=6)
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", 0, "the swipe opens the overview with the same tabs")
    q.shot("overview-from-swipe-up")
    q.step("«Готово»: the same page")
    q.tap(id="relay-tab-overview-done")
    q.not_see(id="relay-tab-overview", timeout=4)
    q.see("DHL", ocr="only", timeout=8)
