"""TABS-F9 (rc-4), a double tap on the tab bar's browser button: the person ends on the browser (one new start page),
not back on the chat list with the page minimized.

Found by black-box QA on rc-4 (f545982894, lane rc2): with no tab of the person's, two quick taps on the button (as
people do on a button that seems not to answer) open the start page and at once minimize it: the chat list is back,
Telegram's strip reads «Новая вкладка», and the overview lists one tab. The second tap lands on the button while the
browser slides in and acts as «toggle». Telegram's own buttons ignore a tap during the transition.

Flow: no tab (close any from the overview) → a double tap on the button → still true: the browser is up
(start page), the overview later lists exactly one tab.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "otter"))
from _otter_common import to_root  # noqa: E402

META = {
    "id": "browser/tabbar-button-double-tap",
    "title": "A double tap on the tab bar's browser button leaves the browser open (one start page), not minimized",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F9"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-085"],
    "surfaces": ["relay-browser-entry-tabbar"],
}

BUTTON = "relay-browser-entry-tabbar"
ALL_TABS = ("All Tabs", "Все вкладки")


def close_all_tabs(q):
    q.long_press(id=BUTTON, hold=0.9)
    q.see(ALL_TABS, ocr="only", timeout=5)
    q.tap_text(ALL_TABS)
    q.see(id="relay-tab-overview", timeout=8)
    time.sleep(1.5)
    for _ in range(8):
        close = q.wait_for(id="relay-tab-card-close-yours", timeout=3)
        if not close:
            break
        q.tap(id="relay-tab-card-close-yours")
        time.sleep(1.2)
    q.check(not q.find(id="relay-tab-card-yours-open"), "no tab of the person's is left")
    if q.find(id="relay-tab-overview-done"):
        q.tap(id="relay-tab-overview-done")
        time.sleep(1.2)


def run(q):
    to_root(q, "chats")
    close_all_tabs(q)
    to_root(q, "chats")
    time.sleep(1.5)
    q.flow_begin("TABS-F9", "a double tap on the browser button with no tab")
    b = q.see(id=BUTTON, timeout=6)
    # One HID session: the touches land ~0.7 s apart on Mojo (measured on a recording; AXe goes no faster), a slow
    # double tap whose second touch meets the browser's ⌄; two tap_xy calls are 1.2-1.8 s apart.
    q.quick_taps([(b.cx, b.cy), (b.cx, b.cy)], "the browser button, a double tap", gap=0.0, hold=0.02, settle=2.5)
    q.shot("after-double-tap")
    q.see(id="relay-browser-start-page", timeout=4)
    q.not_see(("New Tab", "Новая вкладка"), ocr="only", timeout=1.5)   # the minimized strip's title on the chat list
