"""Holding a «From your chats» row on the start page opens Telegram's menu, not the link (rc-1 QA, BROW-052).

Found on a2f961a130: a hold on a chat link row (or an Apps tile) acted as a tap: the page opened. The start page's
Favourites and Recent rows already show Telegram's ContextController on a hold (RelayMenuTrigger); the chat link rows
now do too: Open, Copy Link.

Post-conditions: the hold opens nothing (the start page stays); «Копировать ссылку» closes the menu and the start page
is still there.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_browser, seed_chat_links  # noqa: E402

META = {
    "id": "browser/start-hold-menu",
    "title": "A hold on a chat link row is Telegram's menu",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["START-HOLD"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-052"],
    "surfaces": ["relay-start-chat-"],
}


def run(q):
    posted = seed_chat_links(q, 'start-hold')
    try:
        _run(q)
    finally:
        try:
            q.seed("person_delete", post_id=posted["id"])
        except Exception:  # noqa: BLE001 - the original failure is what matters
            pass


def _run(q):
    q.flow_begin("START-HOLD", "start page → hold a From your chats row")
    open_browser(q)
    q.see(id="relay-start-chat-0", timeout=8)
    q.step("Touch and hold the first «From your chats» row")
    q.long_press(None, id="relay-start-chat-0", hold=1.0)
    q.shot("chat-link-menu")
    q.see(("Copy Link", "Копировать ссылку"), ocr="only", timeout=4)
    # (The menu's overlay hides the page from the accessibility tree: the start page is checked once it is closed.)
    q.step("Copy Link: the menu goes, nothing opened")
    q.tap_text(("Copy Link", "Копировать ссылку"))
    q.not_see(("Copy Link", "Копировать ссылку"), ocr="only", timeout=4)
    q.see(id="relay-browser-start-page", timeout=4)
    q.see(("FROM YOUR CHATS", "ИЗ ВАШИХ ЧАТОВ"), ocr="only", timeout=4)
