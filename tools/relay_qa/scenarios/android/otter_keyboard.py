"""Android, OTTER-F3 (keyboard): in a chat with the otter bottom right, the keyboard rises and the otter moves up with
the composer; the keyboard goes and the otter returns to its corner."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import (chat_list, composer, corner_of, drag_to, ensure_on, expect, open_town_square, otter,  # noqa: E402
                            place_top_right, screen_size)

META = {
    "id": "android/otter-keyboard",
    "title": "Android: the otter moves up out of the keyboard's and the composer's way and comes back",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F3"],
    "tags": ["android", "otter"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    ensure_on(q)
    o = place_top_right(q)
    w, h = screen_size(q)
    drag_to(q, o, w - 90, h - 230)
    open_town_square(q)
    time.sleep(1.0)
    # In a chat a bottom-corner otter goes to the top (OTTE-015); the person drags it back down, which wins for the visit.
    o = otter(q)
    expect(q, o is not None and corner_of(q, o) == "tr", "in the chat the otter is not in the top right: %r" % o)
    drag_to(q, o, w - 90, h - 230)
    time.sleep(1.0)
    o = otter(q)
    expect(q, o is not None and corner_of(q, o) == "br", "the person's drag to the bottom right did not win in the chat: %r" % o)
    rest = o.y
    q.flow_begin("OTTER-F3", "the keyboard rises")
    q.tap(type="TextField")
    time.sleep(2.0)
    o = otter(q)
    c = composer(q)
    expect(q, o is not None and c is not None, "no otter or composer with the keyboard up")
    expect(q, o.y + o.h <= c.y + 1, "the otter is over the composer with the keyboard: %r vs %r" % (o, c))
    expect(q, o.y < rest - 100, "the otter did not move up with the keyboard (%.0f -> %.0f)" % (rest, o.y))
    q.shot("keyboard-up")
    q.step("The keyboard goes: back to the corner")
    q.key("back")
    time.sleep(1.5)
    o = otter(q)
    expect(q, o is not None and abs(o.y - rest) < 8, "the otter did not return (%.0f vs %.0f)" % (o.y if o else -1, rest))
    q.shot("keyboard-down")
    q.key("back")
    time.sleep(1.0)
    chat_list(q)
    place_top_right(q)
