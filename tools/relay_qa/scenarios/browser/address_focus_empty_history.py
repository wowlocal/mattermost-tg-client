"""With no browsing history, focusing the empty bar over the start page shows a blank white sheet (rc-1 QA).

A new person (or one who just used ⋯ → Clear Browsing History) opens Apps → Browser: the start page lists
«From your chats». A tap on «Search or address» replaces all of it with an empty white sheet: no sites (there are
none), no «From your chats», no hint, nothing. Spec (checklist N9): focusing the bar on the start page shows the hub's
suggestions; B6 (BROW-006) fixed the blank sheet only for a person who has sites.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, open_browser, seed_chat_links  # noqa: E402

META = {
    "id": "browser/address-focus-empty-history",
    "title": "Focusing the bar with no history is not a blank sheet",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["N9"],
    "tags": ["browser", "regression"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: Relay's typing list; the iPad keeps Telegram's address list (docs/relay-browser-v2.md, Phase 2)
    "bugs": ["BROW-043"],
    "surfaces": ["relay-browser-address", "relay-browser-menu"],
}


def run(q):
    # «Из ваших чатов» needs links in the person's chats (a fresh rc-3 lane has none): one message with links.
    posted = seed_chat_links(q, "empty-history")
    try:
        _run(q)
    finally:
        try:
            q.seed("person_delete", post_id=posted["id"])
        except Exception:  # noqa: BLE001 - the original failure is what matters
            pass


def _run(q):
    q.flow_begin("N9", "no history; focus the bar over the start page")
    open_browser(q)
    q.step("⋯ → Clear Browsing History (a person with no history)")
    bar(q, "relay-browser-menu", "Menu", "Меню")
    q.tap_text(("Clear Browsing History", "Очистить историю"))
    q.see(id="relay-browser-start-page", timeout=6)
    q.see(("FROM YOUR CHATS", "ИЗ ВАШИХ ЧАТОВ"), ocr="only", timeout=6)
    q.shot("start-page-no-history")
    q.step("Tap the empty bar")
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.shot("first-focus-no-history")
    q.see(("FROM YOUR CHATS", "ИЗ ВАШИХ ЧАТОВ", "Sites", "Сайты", "Search", "Поиск", "No recent", "Нет недавних"),
          ocr="only", timeout=4)
