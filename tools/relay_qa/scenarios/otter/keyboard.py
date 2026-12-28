"""OTTER-F3: in a chat with the otter bottom right, the person taps the composer → the keyboard rises and the otter moves
up with it, above the composer → the keyboard goes → the otter is back in its corner."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (H, OTTER, composer, expect, expect_above, open_chat, otter, place, reset, to_root)  # noqa: E402

META = {"id": "otter/keyboard", "title": "The keyboard pushes the otter up; it never covers the composer",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F3"], "tags": ["otter", "ipad"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    place(q, "br")
    open_chat(q, "Town Square")
    H(q)
    before = otter(q)
    expect_above(q, before, composer(q), "composer")
    q.flow_begin("OTTER-F3", "the keyboard comes up under the otter")
    c = composer(q)
    q.tap_xy(c.cx, c.cy, "the composer (Telegram's TextArea, no label)")
    time.sleep(1.8)
    up = otter(q)
    c = composer(q)
    if c.y > q.screen_h * 0.8:
        # The lane's simulators type through a hardware keyboard (the runner keeps the US hardware layout), so iOS
        # shows no on-screen keyboard: the composer is focused, nothing rises. The rise itself is the layout's input
        # height, pinned by RelayOtterGeometryTests (bottomLimitPerSpan); here: still above the focused composer.
        q.log("no on-screen keyboard (hardware keyboard): the rise is not exercised on this lane")
        expect_above(q, up, c, "focused composer")
        q.shot("composer-focused")
    else:
        expect_above(q, up, c, "composer over the keyboard")
        expect(q, up.y < before.y - 100, "the otter did not move up with the keyboard (%.0f -> %.0f)" % (before.y, up.y))
        q.shot("keyboard-up")
        # The keyboard goes with a swipe down over the messages (Telegram's interactive dismissal).
        q.swipe("down", at=(0.5, 0.35), distance=0.3)
        time.sleep(1.5)
        after = otter(q)
        expect(q, abs(after.y - before.y) <= 4, "the otter did not return to its corner (%.0f, was %.0f)" % (after.y, before.y))
        q.shot("keyboard-down")
    to_root(q, "chats")
    reset(q)
