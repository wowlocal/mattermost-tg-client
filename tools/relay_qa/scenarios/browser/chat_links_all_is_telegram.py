"""The start page's «Все» (From your chats) opens Telegram's own list screen, not a UIKit sheet (rc-1 UX, BROW-049).

Found on 45a8f9d8ca: «Все» beside FROM YOUR CHATS presented a UITableViewController in a UINavigationController in a
UISheetPresentationController (system grabber, iOS's round ✓ for Done, sentence-case title, system colours). Telegram's
list screens are ItemListController with Telegram's navigation bar and a «Готово»/«Done» text button in the accent
colour, presented the way Telegram presents its list modals.

Post-conditions: the list shows the chats' links under Telegram's title; «Готово» closes it and the start page is as it
was (still the start page, FROM YOUR CHATS still there).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_browser, seed_chat_links  # noqa: E402

META = {
    "id": "browser/chat-links-all-is-telegram",
    "title": "«Все» under From your chats is Telegram's list",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["START-ALL"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-049"],
    "surfaces": ["relay-start-chats-all", "relay-start-chats-list"],
}


def run(q):
    posted = seed_chat_links(q, 'chat-links-all')
    try:
        _run(q)
    finally:
        try:
            q.seed("person_delete", post_id=posted["id"])
        except Exception:  # noqa: BLE001 - the original failure is what matters
            pass


def _run(q):
    q.flow_begin("START-ALL", "start page → «Все» under From your chats → Done")
    open_browser(q)
    q.see(id="relay-start-chats-all", timeout=8)
    q.step("Tap «Все» beside FROM YOUR CHATS")
    q.tap(id="relay-start-chats-all")
    q.see(id="relay-start-chats-list", timeout=6)
    q.shot("chat-links-all")
    q.step("Telegram's list: its title and a «Готово» text button (not iOS's ✓)")
    q.see(("From Your Chats", "Из ваших чатов"), ocr="only", timeout=4)
    q.see(("Done", "Готово"), ocr="only", timeout=4)
    q.step("Tap «Готово»: the list goes, the start page is as it was")
    q.tap_text(("Done", "Готово"), exact=True)
    q.not_see(id="relay-start-chats-list", timeout=4)
    q.see(id="relay-browser-start-page", timeout=4)
    q.see(("FROM YOUR CHATS", "ИЗ ВАШИХ ЧАТОВ"), ocr="only", timeout=4)
    q.shot("chat-links-all-closed")
