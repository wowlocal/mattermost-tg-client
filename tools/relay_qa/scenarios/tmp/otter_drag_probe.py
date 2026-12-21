"""Probe (not a gate scenario): on the iPad, drag the otter from its default corner to the lower left at several
speeds and record where it lands: the window's frame and the otter's own tucked state. Answers whether
otter/drag-snap's tucked iPad states are the app or the drag's speed."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "otter"))
from _otter_common import OTTER, otter, otter_state, reset, to_root  # noqa: E402

META = {"id": "tmp/otter-drag-probe", "title": "Probe: otter drag speed vs tuck on the iPad", "flows": [],
        "tags": ["tmp"], "surfaces": [OTTER]}


def run(q):
    to_root(q, "chats")
    for duration in (1.4, 3.0, 5.0, 8.0):
        reset(q)
        o = otter(q)
        q.drag(o.cx, o.cy, 90, q.screen_h * 0.72, "the otter to the lower left in %.1f s" % duration, duration=duration)
        time.sleep(1.2)
        o = otter(q)
        st = otter_state(q)
        q.log("PROBE duration %.1f s (%.0f pt/s): frame %.0f,%.0f %.0fx%.0f corner %s tucked %s" % (
            duration, ((o.cx - 90) ** 2 + (o.cy - q.screen_h * 0.72) ** 2) ** 0.5 / duration,
            o.x, o.y, o.w, o.h, st.get("corner"), st.get("tucked")))
        q.shot("probe-%s" % str(duration).replace(".", "_"))
        q.check(True, "probe recorded")
    reset(q)
