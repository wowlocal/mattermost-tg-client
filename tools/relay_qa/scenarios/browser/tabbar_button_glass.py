"""TABS-F9 (rc-4): the browser button left of the floating tab bar is «the Apps circle's size, glass and place,
mirrored». On f545982894 (app f4331d19eb) only the compass glyph is drawn, grey, with no glass circle: on every root
screen it reads as a disabled icon beside the tab bar, while the Apps circle on the right has its glass and rim.

Flow: the chat list → the two round buttons' frames (the tree) → the screenshot: a rim (a step in colour from the
surface just outside) round the Apps circle and round the browser button → still true: a tap on the button opens the
browser (the button works; only its look is checked here).
"""
import math
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "otter"))
from _pixels import pixels  # noqa: E402
from _otter_common import to_root  # noqa: E402

META = {
    "id": "browser/tabbar-button-glass",
    "title": "The tab bar's browser button is a glass circle like the Apps circle, not a bare grey glyph",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F9"],
    "tags": ["browser", "regression", "ipad"],
    "bugs": ["BROW-082"],
    "surfaces": ["relay-browser-entry-tabbar"],
}

BUTTON = "relay-browser-entry-tabbar"
APPS = "relay-tabbar-accessory"


def rim_angles(p, e):
    """How many of 24 directions round the element's circle show its edge: a colour step (luma > 0.06) between the
    circle's rim band and the surface 8 pt outside it."""
    cx, cy, r0 = e.x + e.w / 2.0, e.y + e.h / 2.0, min(e.w, e.h) / 2.0
    n = 0
    for a in range(24):
        t = a * math.pi / 12
        ref = p.luma(cx + (r0 + 8) * math.cos(t), cy + (r0 + 8) * math.sin(t))
        step = max(abs(p.luma(cx + r * math.cos(t), cy + r * math.sin(t)) - ref) for r in range(int(r0) - 4, int(r0) + 2))
        n += step > 0.06
    return n


def run(q):
    to_root(q, "chats")
    q.flow_begin("TABS-F9", "the browser button looks like the Apps circle, mirrored")
    button = q.see(id=BUTTON, timeout=6)
    apps = q.see(id=APPS, timeout=6)
    q.check(abs(button.w - apps.w) < 2 and abs(button.y - apps.y) < 2, "the two circles have one size and height")
    time.sleep(1.0)
    p = pixels(q)
    a, b = rim_angles(p, apps), rim_angles(p, button)
    # Measured before any touch: a switch to another tab and back redraws the button with its glass (BROW-082's build
    # passed after one). Judged at the end, after the person's tap.
    q.log("rim directions: Apps %d/24, browser %d/24" % (a, b))
    q.shot("tab-bar-two-circles")
    q.step("Tap the button: the person's browser comes up (start page, their tab, or the overview)")
    q.tap(id=BUTTON)
    deadline = time.time() + 8
    opened = False
    while time.time() < deadline and not opened:
        opened = any(q.find(id=i) for i in ("relay-browser-start-page", "relay-tab-overview", "relay-browser-minimize"))
        time.sleep(0.5)
    q.check(opened, "a tap on the button opens the browser")
    q.shot("browser-from-button")
    if q.find(id="relay-tab-overview"):
        q.tap(id="relay-tab-overview-done")
        time.sleep(1.0)
    if q.find(id="relay-browser-minimize"):
        q.tap(id="relay-browser-minimize")
        time.sleep(1.5)
    q.check(a >= 6, "the Apps circle's rim is seen (%d/24): the measurement works on this screen" % a)
    q.check(b >= 6, "the browser button has a glass circle with a rim like the Apps circle (rim in %d/24 directions, "
                    "Apps %d/24)" % (b, a))
