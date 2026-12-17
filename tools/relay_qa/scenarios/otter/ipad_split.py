"""OTTER-F13: iPad split view, the chat list left and a chat right: dragged bottom left the otter sits above the left
column's tab bar; dragged bottom right, above the chat's composer in the right column; the keyboard in the right column
lifts a right-side otter."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (H, OTTER, agent_button, composer, drag_to, expect, expect_above, open_chat, otter, reset,  # noqa: E402
                           to_root)

META = {"id": "otter/ipad-split", "title": "iPad split view: the otter keeps clear of each column's bottom",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F13"], "tags": ["otter", "ipad"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    open_chat(q, "Town Square")
    H(q)
    if q.screen_w < 700:
        q.log("not an iPad: nothing to check")
        otter(q)
        return
    q.flow_begin("OTTER-F13", "bottom left above the tab bar, bottom right above the composer")
    # QA: a drag across the iPad in 1.4 s leaves the finger at ~600 pt/s, over the PiP's 500 pt/s fling: the otter tucked
    # and the old assertions passed on the tucked window. A person slows down at the corner: 4 s, then "not tucked".
    o = drag_to(q, 120, q.screen_h * 0.8, "the otter to the lower left", duration=4.0)
    expect(q, o.x < q.screen_w / 2, "the otter is not on the left")
    expect(q, "tucked" not in (o.value or ""), "the otter tucked instead of landing in the corner (%r)" % o.value)
    expect_above(q, o, agent_button(q), "tab bar")
    q.shot("ipad-bottom-left")
    o = drag_to(q, q.screen_w - 120, q.screen_h * 0.8, "the otter to the lower right", duration=4.0)
    expect(q, o.x > q.screen_w / 2, "the otter is not on the right")
    expect(q, "tucked" not in (o.value or ""), "the otter tucked instead of landing in the corner (%r)" % o.value)
    c = composer(q)
    expect_above(q, o, c, "composer")
    q.shot("ipad-bottom-right")
    q.tap_xy(c.cx, c.cy, "the composer (Telegram's TextArea, no label)")
    time.sleep(1.8)
    up = otter(q)
    expect_above(q, up, composer(q), "composer over the keyboard")
    q.shot("ipad-keyboard")
    q.swipe("down", at=(0.75, 0.35), distance=0.3)
    time.sleep(1.2)
    to_root(q, "chats")
    reset(q)
