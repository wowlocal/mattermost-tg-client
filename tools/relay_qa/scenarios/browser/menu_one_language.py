"""The browser's ⋯ menu is in one language, Telegram's (QA B16, pipeline CHAT-001: «Свернуть в чат» sat over
"Close", "Search", "Reload"…).
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, go, open_browser  # noqa: E402

META = {
    "id": "browser/menu-one-language",
    "title": "⋯ is in Telegram's language only",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["browser", "regression", "l10n", "ipad"],
    "bugs": ["CHAT-001"],
    "surfaces": ["relay-browser-menu"],
}


def run(q):
    open_browser(q)
    go(q, "long.html", ("Длинная страница", "Длинная"))
    bar(q, "relay-browser-menu", "Menu", "Меню")
    # The phone's ⋯ has «Свернуть в чат»; the iPad keeps Telegram's own ⋯ (no minimize at regular width): «Обновить».
    q.see(q.L(("Minimize to Chat", "Reload"), ("Свернуть в чат", "Обновить")), ocr="only", timeout=4)
    rows = [e.label for e in q.screen() if e.type == "Button" and 100 < e.y < q.screen_h - 60]
    ru = q.L(False, True)
    foreign = [r for r in rows if (re.fullmatch(r"[A-Za-z .]+", r) if ru else re.search("[А-Яа-яЁё]", r))]
    q.check(not foreign, "no row in another language: %s" % foreign)
    q.shot("menu")
    q.tap_xy(q.screen_w * 0.5, q.screen_h * 0.06, "outside the menu")
