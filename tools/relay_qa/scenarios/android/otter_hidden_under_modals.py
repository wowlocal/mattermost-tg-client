"""Android, OTTER-F12 (not over everything): with the otter up, a chat's ⋯ menu and a message's menu (Telegram-Android
draws both in the activity's own window) are in front: the otter fades out while each is up and comes back after."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import OTTER, chat_list, ensure_on, expect, open_town_square, otter, place_top_right  # noqa: E402

META = {
    "id": "android/otter-hidden-under-modals",
    "title": "Android: the otter steps aside while a menu is in front",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F12"],
    "tags": ["android", "otter"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    open_town_square(q)
    q.flow_begin("OTTER-F12", "a chat's ⋯ menu")
    q.tap(("More options", "Дополнительные параметры"), exact=True)
    time.sleep(1.0)
    q.not_see(id=OTTER, timeout=2)
    q.shot("chat-menu")
    q.key("back")
    time.sleep(1.0)
    expect(q, otter(q, timeout=4) is not None, "the otter did not come back after the menu")
    q.step("A message's menu (a tap on the newest message, as Telegram-Android opens it)")
    w = q.find(type="TextField")
    if w:
        # Chat rows are drawn, not in the tree: the newest message sits just above the composer.
        q.tap_xy(q.screen_w / 2, w[-1].y - 60, "the newest message, just above the composer (rows are drawn)")
        time.sleep(1.2)
        q.not_see(id=OTTER, timeout=2)
        q.shot("message-menu")
        q.key("back")
        time.sleep(1.0)
        expect(q, otter(q, timeout=4) is not None, "the otter did not come back after the message menu")
    q.key("back")
    time.sleep(0.8)
    chat_list(q)
