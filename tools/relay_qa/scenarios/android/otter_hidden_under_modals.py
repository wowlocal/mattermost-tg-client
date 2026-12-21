"""Android, OTTER-F12 (not over everything): with the otter up, a chat's ⋯ menu and a message's menu (Telegram-Android
draws both in the activity's own window) are in front: the otter fades out while each is up and comes back after.

rc-3 UX r3 (OTTE-016): the chat's ⋮ menu (a popup window growing from the top right, where the visiting otter sits) grew
over a still-shown otter: the otter re-read what is in front only on its 4 Hz tick. Its reds behind the report were this
scenario's own: the tap on «the newest message» landed on a date pill or a service message and opened the Calendar or
Chat settings (full screens). It now taps a message the person just posted, found by its text. The otter is also turned
off and on first, as a person does in Settings (its tick did not restart after that)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import OTTER, chat_list, ensure_on, expect, open_town_square, otter, place_top_right, ui  # noqa: E402

META = {
    "id": "android/otter-hidden-under-modals",
    "title": "Android: the otter steps aside while a menu is in front",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F12"],
    "tags": ["android", "otter", "regression"],
    "bugs": ["OTTE-016"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    ensure_on(q)
    q.step("Turn the otter off and on again (OTTE-016: the re-read stopped with it)")
    ui(q, "ui_settings_set", id="relay.otter", value=False)
    time.sleep(1.5)
    ensure_on(q)
    place_top_right(q)
    marker = "QA menu %s" % time.strftime("%H%M%S")
    q.seed("person_post", message=marker)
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
    mine = q.find(marker, ocr="only")
    w = q.find(type="TextField")
    if mine or w:
        # Chat rows are drawn, not in the tree: the person's own newest message by its text (OCR); else the spot just
        # above the composer (a date pill or a service message there opens a screen, not a menu).
        if mine:
            q.tap_xy(mine[-1].cx, mine[-1].cy, "the person's newest message «%s»" % marker)
        else:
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
