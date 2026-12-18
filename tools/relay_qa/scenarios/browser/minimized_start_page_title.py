"""A minimized start page reads «Новая вкладка» in Telegram's strip, not about:blank (QA B9)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, open_browser  # noqa: E402

META = {
    "id": "browser/minimized-start-page-title",
    "title": "The strip names a minimized start page «Новая вкладка»",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-009"],
    "surfaces": ["relay-browser-menu"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad's browser has no «Свернуть в чат» (put-away is off at regular width)
}


def run(q):
    open_browser(q)
    bar(q, "relay-browser-menu", "Menu", "Меню")
    q.tap_text(q.L("Minimize to Chat", "Свернуть в чат"))
    q.step("Telegram's strip at the bottom of the chats (read off the screen)")
    q.see(q.L("New Tab", "Новая вкладка"), ocr="only", timeout=5)
    q.not_see("about:blank", ocr="only", timeout=1)
    q.shot("strip")
