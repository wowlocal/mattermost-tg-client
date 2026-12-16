"""Android, OTTER-F2 (drag and snap): the person drags the otter to the lower left and lets go: it springs into the
bottom-left corner above the tabs; in a chat it sits above the composer; after a kill and relaunch it is still there."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import (chat_list, composer, corner_of, drag_to, ensure_on, expect, open_town_square, otter,  # noqa: E402
                            place_top_right, screen_size, tab_bar)

META = {
    "id": "android/otter-drag-snap",
    "title": "Android: drag the otter to a corner; it stays above the tabs and the composer, and after a relaunch",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F2"],
    "tags": ["android", "otter"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    ensure_on(q)
    o = place_top_right(q)
    w, h = screen_size(q)
    q.flow_begin("OTTER-F2", "drag to the lower left")
    drag_to(q, o, 90, h - 230)
    o = otter(q)
    expect(q, corner_of(q, o) == "bl", "not in the bottom-left corner: %r" % o)
    t = tab_bar(q)
    if t is not None:
        expect(q, o.y + o.h <= t.y + 1, "the otter is over the tabs: %r vs %r" % (o, t))
    q.shot("bottom-left")
    q.step("A chat: above its composer")
    open_town_square(q)
    o = otter(q)
    c = composer(q)
    expect(q, o is not None and c is not None, "no otter or no composer in the chat")
    expect(q, o.y + o.h <= c.y + 1, "the otter is over the composer: %r vs %r" % (o, c))
    expect(q, corner_of(q, o) == "bl", "the otter left its corner in the chat: %r" % o)
    q.shot("chat-bottom-left")
    q.step("Kill and relaunch: the corner is kept")
    q.launch(settle=8.0)
    chat_list(q)
    o = otter(q, timeout=10)
    expect(q, o is not None and corner_of(q, o) == "bl", "after the relaunch not bottom left: %r" % o)
    q.shot("relaunched-bottom-left")
    place_top_right(q)
