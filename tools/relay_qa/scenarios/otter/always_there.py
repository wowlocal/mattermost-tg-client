"""OTTER-F1: after login the otter is in the bottom-right corner above the tab bar (rc-3 default, RelayOtterDefaults), and it is on the chat list, in a
chat (above its composer), on Settings ▸ Оформление and back — exactly one, never over the composer or the tab bar."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (H, OTTER, agent_button, composer, expect, expect_above, open_chat, otter, reset, settings_page,  # noqa: E402
                           to_root)

META = {"id": "otter/always-there", "title": "The otter is on every screen, bottom right, over nothing it must not cover",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F1"], "tags": ["otter", "smoke", "ipad"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    q.flow_begin("OTTER-F1", "the otter on the chat list, a chat, Settings")
    o = otter(q)
    H(q)
    expect(q, o.x > q.screen_w / 2, "the otter is not on the right (x %.0f)" % o.x)
    expect(q, o.y > q.screen_h / 2, "the otter is not at the bottom (y %.0f)" % o.y)
    # rc-3 size: about 96×104 on a phone, 112×122 on an iPad (25 % smaller than relay/otter's first window).
    expect(q, o.w <= (125 if q.screen_w > 700 else 100), "the otter is larger than the rc-3 default (%.0f×%.0f)" % (o.w, o.h))
    search = q.find(("Search", "Поиск"), ocr="only")
    if search:
        expect(q, o.y > search[0].y + search[0].h + 120, "the otter is near the search field and the first rows (y %.0f)" % o.y)
    q.expect_count(id=OTTER, n=1)
    if q.screen_w > 700 and o.x > q.screen_w / 2:
        # iPad split view: the tab bar is the left column's only; a right-column otter sits above the home indicator.
        expect(q, o.y + o.h <= q.screen_h - 20, "the otter (bottom %.0f) is on the home indicator" % (o.y + o.h))
    else:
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
