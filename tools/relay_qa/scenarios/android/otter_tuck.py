"""Android, OTTER-F4 (tuck to the edge): a fling off the right edge tucks the otter (40 dp showing, dimmed, with the
pull arrow); a tap brings it back to its corner; still one otter."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import (OTTER, chat_list, corner_of, ensure_on, expect, fling, otter, place_top_right,  # noqa: E402
                            screen_size)

META = {
    "id": "android/otter-tuck",
    "title": "Android: fling the otter off the side, tap to bring it back",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F4"],
    "tags": ["android", "otter"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    ensure_on(q)
    o = place_top_right(q)
    w, h = screen_size(q)
    q.flow_begin("OTTER-F4", "fling off the right edge")
    fling(q, o, 260, 0)
    o = otter(q)
    expect(q, o is not None, "the otter is gone after the fling")
    visible = min(o.x + o.w, w) - max(o.x, 0)
    expect(q, 30 <= visible <= 50, "tucked: about 40 dp should show, %.0f do (%r)" % (visible, o))
    expect(q, "tucked" in o.label.lower() or "спрятана" in o.label.lower(), "not described as tucked: %r" % o.label)
    q.shot("tucked")
    q.step("Tap: back to its corner")
    q.tap(id=OTTER)
    time.sleep(1.0)
    o = otter(q)
    expect(q, o is not None and corner_of(q, o) == "tr", "not back top right: %r" % o)
    q.expect_count(id=OTTER, n=1)
    q.shot("untucked")
