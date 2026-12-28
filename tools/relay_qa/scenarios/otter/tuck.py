"""OTTER-F4: the person flings the otter off the right edge → it tucks (40 pt showing, Telegram's PiP blur and arrow)
→ a tap brings it back to its corner → one otter, nothing else changed."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, expect, otter, reset, to_root  # noqa: E402

META = {"id": "otter/tuck", "title": "Fling the otter off the edge: it tucks; a tap brings it back",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F4"], "tags": ["otter", "ipad"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    o = otter(q)
    q.flow_begin("OTTER-F4", "fling off the right edge")
    q.drag(o.cx, o.cy, min(q.screen_w - 2, o.cx + 160), o.cy, "a fast throw to the right", duration=0.12)
    time.sleep(0.8)
    t = otter(q)
    expect(q, "tucked" in (t.value or ""), "the otter is not tucked after the throw (value %r)" % t.value)
    expect(q, t.x > q.screen_w - 60, "a tucked otter shows more than its edge (x %.0f)" % t.x)
    q.expect_count(id=OTTER, n=1)
    q.shot("tucked")
    q.tap_xy(min(q.screen_w - 12, t.x + 20), t.cy, "the tucked otter's visible edge")
    time.sleep(0.9)
    back = otter(q)
    expect(q, "tucked" not in (back.value or ""), "the otter stayed tucked after a tap")
    expect(q, back.x + back.w <= q.screen_w and abs(back.y - o.y) <= 4, "the otter did not come back to its corner (%.0f, %.0f)" % (back.x, back.y))
    q.not_see(id="relay-agent-sheet", timeout=1.5)
    q.shot("untucked")
    reset(q)
