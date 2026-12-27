"""A tab's card shows its title in full: «Новая вкладка», not «Новая вкл…» (pipeline BROW-020).

The card's footer gave the title 93 pt of a 179 pt card at 16 pt; Telegram-sized type and a smaller ✕ (44 pt touch)
leave it room.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/card-title-full",
    "title": "A start page's card reads «Новая вкладка» in full",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-020"],
    "surfaces": ["relay-tab-card-"],
}


def run(q):
    open_browser(q)
    open_tabs(q)
    q.step("The start page's card names the tab in full (read off the screen)")
    q.see(q.L("New Tab", "Новая вкладка"), ocr="only", timeout=4)
    q.shot("overview-start-page-card")
    q.tap(id="relay-tab-overview-done")
