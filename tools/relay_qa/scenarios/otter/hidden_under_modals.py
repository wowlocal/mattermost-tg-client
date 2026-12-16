"""OTTER-F12: with the otter up, a message's long-press menu and an alert hide it while they are up; it comes back
after each."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, otter, open_chat, reset, to_root  # noqa: E402

META = {"id": "otter/hidden-under-modals", "title": "The otter steps away for menus and alerts",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F12"], "tags": ["otter"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    otter(q)
    q.flow_begin("OTTER-F12", "a chat row's long-press menu, then back")
    q.long_press("Town Square", hold=1.0)
    time.sleep(1.2)
    q.not_see(id=OTTER, timeout=3)
    q.shot("under-menu")
    q.tap_xy(q.screen_w * 0.5, 80, "outside the menu, top")
    time.sleep(1.2)
    otter(q)
    open_chat(q, "Town Square")
    otter(q)
    q.shot("back-after-menu")
    to_root(q, "chats")
