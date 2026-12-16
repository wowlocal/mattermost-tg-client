"""Screenshots of each mood for the UX review (decision 6). The mood is forced by the debug remote (SETUP); what is
asserted is that the window says that mood and shows its badge where it has one."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import OTTER, expect, force_mood, otter, reset, to_root, wait_mood  # noqa: E402

META = {"id": "otter/moods-shots", "title": "Each mood of the otter, for the review", "spec": "docs/relay-otter.md",
        "flows": [], "tags": ["otter"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    o = otter(q)
    # Into the open middle of the chat list's right side and back to its corner by hand (the window is looked at
    # where a person keeps it).
    q.drag(o.cx, o.cy, o.cx - 40, o.cy + 30, "a small nudge of the window, it springs back", duration=1.0)
    otter(q)
    for mood in ("idle", "thinking", "speaking", "needsYou", "done"):
        force_mood(q, mood)
        expect(q, wait_mood(q, mood, timeout=3), "the otter does not show %s" % mood)
        if mood in ("needsYou", "done"):
            expect(q, "badge" in (otter(q).value or ""), "no badge in %s" % mood)
        time.sleep(0.5)
        q.shot("mood-" + mood)
    force_mood(q, "auto")
    reset(q)
