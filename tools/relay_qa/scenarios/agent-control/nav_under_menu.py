"""Regression AGEN-019: «never yank» counts an open message context menu. In the agent's DM the person long-presses a
message; the agent asks for a navigation meanwhile → nothing moves under the menu: Telegram's in-app banner instead
(outcome banner, busy modal), the menu stays; after the menu, the banner's tap goes there. (rc-2: the menu lives in the
root's overlay containers, which the busy check's window walk missed, and the app navigated away under it.)"""
import os
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import BOT, close_bar_if_any, expect, hold, screen, scroll_to_text, to_root, ui  # noqa: E402

META = {
    "id": "agent-control/nav-under-menu",
    "title": "A message's menu is open: the agent's navigation is a banner, nothing moves under the menu",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F4"],
    "tags": ["agent-control", "navigation", "regression", "ipad"],
    "bugs": ["AGEN-019"],
    "surfaces": ["relay-agent-nav-banner"],
}


def menu_items(q):
    """Telegram's message menu: its Reply row (read on screen: the menu is drawn over the chat). OCR may read the row's
    icon as a character or two before the word («С Ответить»)."""
    word = q.L("Reply", "Ответить")
    return [e for e in q.find(word, ocr="only") if e.label.endswith(word) and len(e.label) <= len(word) + 3]


def run(q):
    hold(q)                                    # the banner stays until tapped (SETUP), so no 5 s timer decides
    to_root(q, "chats")
    close_bar_if_any(q)
    text = "Меню открыто %d" % (uuid.uuid4().int % 9000 + 1000)
    q.seed("bot_post", message=text)
    time.sleep(1.5)
    # The agent's row on the chat list (a row, not the tab bar's agent button; on iPad in the list's column). A row
    # the list has scrolled under the folder tabs is tapped on its lower part.
    q.screen()
    for attempt in range(2):
        rows = [e for e in q.find(BOT) if e.type == "GenericElement" and e.h >= 50 and e.y + e.h > 170
                and e.cy < q.screen_h - 130 and not (q.screen_w >= 700 and e.x >= 300)]
        if rows:
            row = sorted(rows, key=lambda e: e.cy)[0]
            q.tap_xy(row.cx, max(row.cy, row.y + row.h * 0.75), "the agent's chat row")
        else:
            q.tap(BOT, type="GenericElement")
        time.sleep(1.8)
        if screen(q).get("kind") in ("chat", "thread"):
            break
    time.sleep(1.8)
    dm = screen(q)
    expect(q, dm.get("kind") in ("chat", "thread"), "the agent's DM is not open: %s" % dm)

    q.flow_begin("AC-NAV-F4", "a message's menu is open when the agent asks to navigate")
    msg = scroll_to_text(q, text)
    q.d.op("tap", x=msg.cx, y=msg.cy, hold=1.0)
    q.real_inputs += 1
    q.log("LONG-PRESS %r" % msg)
    time.sleep(1.2)
    expect(q, bool(menu_items(q)), "the message's menu did not open")
    q.shot("menu-open")
    out = ui(q, "ui_navigate", route={"to": "settings", "page": "appearance"})
    time.sleep(1.0)
    now = screen(q)
    still_menu = bool(menu_items(q))
    q.shot("menu-and-banner")
    expect(q, out.get("outcome") == "banner" and out.get("busy") == "modal",
           "the agent's navigation was not held back by the open menu: %s" % out)
    expect(q, now.get("kind") == dm.get("kind") and now.get("channel") == dm.get("channel"),
           "the app moved away from the DM under the menu: %s" % now)
    expect(q, still_menu, "the menu is gone")

    q.step("Close the menu; the banner goes there")
    copy = menu_items(q)[0]
    # The menu closes on a tap outside it: the chat's dimmed area beside the menu's rows, below the banner.
    q.tap_xy(q.screen_w - 12, max(copy.cy, q.screen_h * 0.5), "outside the message's menu (its blurred background)")
    time.sleep(1.0)
    expect(q, not menu_items(q), "the menu did not close")
    q.tap(id="relay-agent-nav-banner")
    time.sleep(1.5)
    expect(q, screen(q).get("page") == "appearance", "the banner did not open Appearance")
    q.back()
    time.sleep(1.0)
    hold(q, False)
