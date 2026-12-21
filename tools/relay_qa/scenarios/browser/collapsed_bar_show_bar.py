"""A tap on the collapsed address capsule brings the bar back (relay-browser-show-bar, «Показать панель»;
docs/relay-browser-ui-v4.md: the bar collapses on scroll, «a tap on the capsule (or around it) brings the bar back», as
Safari's small bar). rc-3 gate coverage: the control was seen by browser/collapsed-bar-swipe-keeps-tab but never tapped.

Flow: the long page → scroll so the bar collapses → tap the capsule → the full bar (⧉, ⋯, the address) is back →
still true: the same page and the same number of tabs; a scroll collapses it again.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402

META = {
    "id": "browser/collapsed-bar-show-bar",
    "title": "A tap on the collapsed capsule shows the full bar again; the page and the tabs stay",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": [],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar
    "tags": ["browser"],
    "surfaces": ["relay-browser-show-bar"],
}


def tabs_value(q):
    return (q.see(id="relay-browser-tabs", timeout=6).value or "")


def run(q):
    open_browser(q)
    go(q, "long.html", "Статья")
    full = q.see(id="relay-browser-address", timeout=6)
    q.check(full.h >= 40, "the bar is full before the scroll (address %.0f pt high)" % full.h)
    tabs = tabs_value(q)
    url = full.value
    q.step("Scroll the page so the bar collapses")
    q.swipe("up", at=(0.5, 0.6), distance=0.4, settle=1.5)
    show = q.see(id="relay-browser-show-bar", timeout=4)
    capsule = q.see(id="relay-browser-address", timeout=4)
    q.check(capsule.h < 40, "the bar is collapsed (capsule %.0f pt high)" % capsule.h)
    q.not_see(id="relay-browser-tabs", timeout=1)
    q.shot("collapsed")
    q.step("Tap the collapsed capsule")
    q.tap(id="relay-browser-show-bar")
    time.sleep(1.0)
    back = q.see(id="relay-browser-address", timeout=4)
    q.check(back.h >= 40, "the full bar is back (address %.0f pt high)" % back.h)
    q.not_see(id="relay-browser-show-bar", timeout=1)
    q.check(back.value == url, "the same page (%r, was %r)" % (back.value, url))
    q.check(tabs_value(q) == tabs, "the same tabs (%r, was %r)" % (tabs_value(q), tabs))
    q.see(id="relay-browser-menu", timeout=2)
    q.see("Статья", ocr="only", timeout=4)
    q.shot("bar-back")
    q.log("show-bar was %.0f,%.0f %.0fx%.0f" % (show.x, show.y, show.w, show.h))
    q.step("Still true: a scroll collapses it again")
    q.swipe("up", at=(0.5, 0.6), distance=0.4, settle=1.5)
    q.see(id="relay-browser-show-bar", timeout=4)
