"""OTTER-F1: after login the otter is in the top-right corner below the navigation bar, and it is on the chat list, in a
chat (above its composer), on Settings ▸ Оформление and back — exactly one, never over the composer or the tab bar."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (H, OTTER, agent_button, composer, expect, expect_above, open_chat, otter, reset, settings_page,  # noqa: E402
                           to_root)

META = {"id": "otter/always-there", "title": "The otter is on every screen, top right, over nothing it must not cover",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F1"], "tags": ["otter", "smoke"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    q.flow_begin("OTTER-F1", "the otter on the chat list, a chat, Settings")
    o = otter(q)
    H(q)
    expect(q, o.x > q.screen_w / 2, "the otter is not on the right (x %.0f)" % o.x)
    expect(q, o.y < q.screen_h / 3, "the otter is not at the top (y %.0f)" % o.y)
    expect(q, o.y >= 60, "the otter is under the status bar (y %.0f)" % o.y)
    q.expect_count(id=OTTER, n=1)
    expect_above(q, o, agent_button(q), "tab bar")
    q.shot("chat-list")
    open_chat(q, "Town Square")
    o = otter(q)
    expect_above(q, o, composer(q), "composer")
    q.expect_count(id=OTTER, n=1)
    q.shot("chat")
    to_root(q, "chats")
    settings_page(q, "Appearance", "Оформление")
    otter(q)
    q.expect_count(id=OTTER, n=1)
    q.shot("settings-appearance")
    q.back()
    time.sleep(1.0)
    otter(q)
    to_root(q, "chats")
