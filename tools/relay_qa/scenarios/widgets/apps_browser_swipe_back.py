"""rc-4.1: the browser over an app's card in the Apps drawer, swiped back: a swipe given up half way leaves the browser,
the full one comes back to the card, still up on the same page, and its next link opens again."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _apps_browser_matrix import APPS, clear, follow, show  # noqa: E402

META = {
    "id": "widgets/apps-browser-swipe-back",
    "title": "Swiping the browser back, given up and then done, comes back to the app's card in the drawer",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["LINK-F6"],
    "tags": ["widgets", "hub", "apps", "regression"],
    "bugs": ["HUB-029"],
    "platforms": ["ios"],
    "run_on": {"size": ["default", "small", "large"]},
}
MARKER = "Ways inside"


def run(q):
    name, files = APPS["qa-ways-card"]
    q.seed("app_push", slug="qa-ways-card", name=name, files=files)
    q.seed("wait", seconds=3.0)
    q.flow_begin("LINK-F6", "swipe back from the browser, given up, then done")
    show(q, "drawer", "Ways tile A", MARKER)
    link = clear(q, "Blank target")
    q.tap_xy(link.cx, link.cy, "the card's link")
    q.see(id="relay-browser-address", timeout=12)
    time.sleep(2.0)
    y = q.screen_h * 0.5
    q.drag(2, y, q.screen_w * 0.13, y, "a slow short swipe back, given up", duration=1.5, settle=2.0)
    q.check(not clear(q, MARKER), "the browser stays after a swipe given up")
    q.shot("swipe-given-up")
    q.drag(2, y, q.screen_w * 0.95, y, "the swipe back", duration=0.4, settle=2.5)
    q.check(bool(clear(q, MARKER)), "the card is there again")
    q.shot("back-on-the-card")
    q.check(follow(q, "Same window", "in_app", MARKER) is None, "the card's next link opens and comes back too")
