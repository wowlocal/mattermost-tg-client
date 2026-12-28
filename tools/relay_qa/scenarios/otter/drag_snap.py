"""OTTER-F2: the person drags the otter to the lower left and lets go → it springs into the bottom-left corner above the
tab bar → in a chat it goes to the top left under the header (OTTE-014, Telegram's PiP; the saved corner stays; on the
iPad it stays bottom left over the chat list) → after a relaunch it is still bottom left."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (H, OTTER, agent_button, composer, drag_to, expect, expect_above, open_chat, otter, reset,  # noqa: E402
                           to_root)

META = {"start_at_chats": True,
        "id": "otter/drag-snap", "title": "Drag the otter to a corner: it snaps there, above the tab bar and the composer, and stays",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F2"], "tags": ["otter", "smoke", "ipad"], "surfaces": [OTTER]}


def untucked(q, o, when):
    """In the corner, not tucked: the whole window (rc-3: 96-112 pt wide), not the 44 pt tab at the edge that a fling
    leaves (x < 20 alone holds for both)."""
    expect(q, o.w >= 90, "%s the otter is tucked at the edge (%.0f pt wide), not in the corner" % (when, o.w))


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    q.flow_begin("OTTER-F2", "drag to the lower left")
    # A slow drag at the same pace on every screen (~220 pt/s, as 1.4 s across the iPhone): 1.4 s across the iPad
    # (~520 pt/s) is a fling, and Telegram's PiP projects a fling past the edge into a tuck (QA rc-3 final probe
    # 20261221-031221: 1.4 s tucked, 3 s and 5 s in the corner).
    start = otter(q)
    distance = ((start.cx - 90) ** 2 + (start.cy - q.screen_h * 0.72) ** 2) ** 0.5
    o = drag_to(q, 90, q.screen_h * 0.72, "the otter to the lower left, slowly", duration=max(1.4, distance / 220.0))
    expect(q, o.x < 20, "the otter did not snap to the left edge (x %.0f)" % o.x)
    untucked(q, o, "after the drag")
    expect(q, o.y > q.screen_h / 2, "the otter did not snap to the bottom (y %.0f)" % o.y)
    expect_above(q, o, agent_button(q), "tab bar")
    q.shot("bottom-left-chat-list")
    open_chat(q, "Town Square")
    time.sleep(1.0)
    o = otter(q)
    if q.screen_w > 700:
        # iPad: the chat opens in the detail column and a bottom-left otter is over the chat list, not the chat, so it
        # stays where it is (OTTE-014 visits only over the chat's column; ux-review r3 of rc-3).
        expect(q, o.x < 20 and o.y > q.screen_h / 2, "on the iPad the bottom-left otter over the chat list moved (%.0f, %.0f)" % (o.x, o.y))
        untucked(q, o, "with a chat open")
        q.shot("bottom-left-ipad-chat")
    else:
        expect(q, o.x < 20 and o.y < q.screen_h / 3, "in the chat the otter is not in the top-left corner (%.0f, %.0f)" % (o.x, o.y))
        expect_above(q, o, composer(q), "composer")
        q.shot("top-left-chat")
    q.launch()
    time.sleep(4.0)
    to_root(q, "chats")
    o = otter(q, timeout=10)
    expect(q, o.x < 20 and o.y > q.screen_h / 3, "after a relaunch the otter is not bottom left (%.0f, %.0f)" % (o.x, o.y))
    untucked(q, o, "after a relaunch")
    q.shot("bottom-left-relaunch")
    to_root(q, "chats")
    reset(q)
