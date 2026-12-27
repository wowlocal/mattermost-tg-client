"""A sideways swipe on the collapsed address capsule must not close the browser (docs/relay-browser-ui-v4.md, «Things
this could break»: Telegram's swipe back starts on the bar only at the screen's edge; edge cases: «a swipe during the
collapse (the pan is off when the bar is collapsed)»).

Found by the rc-3 full-suite QA (2026-12-17) on d7aac2b422: scroll a page so the bar collapses into the small
capsule, swipe the capsule to the right (as on the full bar to change tabs) → Telegram's swipe back takes it and the
tab is closed. The same swipe on the page itself, or on the full bar, keeps the browser.

Fixed (rc-3 round 2): the collapsed capsule walks the tabs like the full bar (Safari's small bar), so with DNS before
the long page the swipe shows DNS; the long page stays a tab.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, only_this_tab, open_tabs, own_tabs  # noqa: E402

META = {
    "id": "browser/collapsed-bar-swipe-keeps-tab",
    "title": "Swipe on the collapsed capsule: the browser and its tab stay",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F3"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar
    "tags": ["browser", "regression"],
    "bugs": ["BROW-070"],
    "surfaces": ["relay-browser-"],
}


def run(q):
    q.flow_begin("UI4-F3", "the collapsed bar swiped sideways")
    only_this_tab(q)
    go(q, "dns.html", "RTX 5070")
    open_tabs(q)
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=10)
    go(q, "long.html", "Статья")
    before = own_tabs(q)
    q.step("Scroll the page so the bar collapses")
    q.swipe("up", at=(0.5, 0.6), distance=0.4, settle=1.5)
    q.see(id="relay-browser-show-bar", timeout=4)
    capsule = q.see(id="relay-browser-address", timeout=4)
    q.check(capsule.h < 40, "the bar is collapsed (capsule %.0f pt high)" % capsule.h)
    q.shot("collapsed")
    q.step("Swipe the collapsed capsule to the right, from its centre")
    q.swipe("right", at=capsule, distance=150.0 / q.screen_w, settle=2.0)
    q.shot("after-swipe")
    q.check(bool(q.wait_for(id="relay-browser-address", timeout=3)),
            "the browser is still open after a sideways swipe on its collapsed capsule (it was closed)")
    q.see("RTX 5070", ocr="only", timeout=8)
    q.shot("previous-tab")
    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", 0, "a swipe on the collapsed bar closes no tab")
    q.see("Длинная страница", type="Button", ocr=False)
    q.tap(id="relay-tab-overview-done")
