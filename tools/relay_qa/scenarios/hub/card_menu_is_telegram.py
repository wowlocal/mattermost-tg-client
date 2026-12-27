"""A long press on a Hub card opens Telegram's context menu (the card lifted, Telegram's rows), not UIKit's.

QA 2026-12-14 (H1): the band's, the panel's and the Apps tiles' long press opened iOS's system UIMenu with its own
preview, which drew the card offset over its neighbour. Telegram lifts the item and shows its ContextController
(the chat list's own long press is the reference). Seed: at least one Hub card for the account.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import first_card, open_band, start  # noqa: E402

META = {
    "id": "hub/card-menu-is-telegram",
    "title": "A Hub card's long press is Telegram's context menu",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F3"],
    "tags": ["hub", "regression", "parity", "ipad"],
    "bugs": ["HUB-004"],
    "surfaces": ["relay-hub-card-"],
}


def back_label(text):
    # Vision sometimes reads Telegram's leading chevron as "<" or "+". A chat preview behind the
    # menu containing e.g. "backlog" is never the Back row (HUB-004 on the original broken build).
    return re.fullmatch(r"[^\w]*(?:Back|Назад)\s*", text, re.IGNORECASE) is not None


def run(q):
    start(q, "qa-a")
    q.flow_begin("HUB-F3", "long press a card")
    open_band(q)
    card = first_card(q)
    q.long_press(None, id=card.id, hold=1.0)
    # Telegram's menu: its header names the bot, then the rows; Remove last.
    q.see(("from ", "от "), ocr="only", timeout=4)
    q.see(("Remove", "Удалить"), ocr="only")
    q.see(("Open Chat with", "Открыть чат с"), ocr="only")
    q.shot("card-menu")
    q.step("Hide for Now pushes its options with Back (Telegram's submenu), Back returns")
    q.tap_text(("Hide for Now", "Скрыть на время"))
    hour = q.see(("1 Hour", "На 1 час"), ocr="only")
    back = q.see(("Back", "Назад"), ocr="only", above=hour.y)
    q.check(back_label(back.label), "the submenu has its own Back row above the durations")
    q.shot("hide-for-now-submenu")
    q.tap_xy(back.cx, back.cy, "the submenu's Back row")
    q.see(("Remove", "Удалить"), ocr="only")
    q.step("A tap outside closes the menu and the card is back in place")
    # Below the menu: a tap on the status bar's strip (the old 6 % point) does not reach the menu's dimmed layer on
    # the iPhone Air (its status bar is taller), in Telegram as here.
    remove = q.see(("Remove", "Удалить"), ocr="only")
    q.tap_xy(q.screen_w * 0.5, min(q.screen_h - 140, remove.y + remove.h + 90), "the dimmed area below the menu")
    q.not_see(("Remove", "Удалить"), ocr="only", exact=True, timeout=3)  # exact: a chat preview behind may read «• Удалить»
    q.see(id=card.id)
