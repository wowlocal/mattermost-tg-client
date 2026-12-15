"""VoiceOver reads the browser alone: not the chat list and the tab bar under the start page, nor the browser and
the chats under the tab overview (pipeline BROW-014).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/voiceover-only-the-browser",
    "title": "The start page and the overview hide what they cover from VoiceOver",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["browser", "regression", "a11y"],
    "bugs": ["BROW-014"],
    "surfaces": ["relay-browser-", "relay-tab-"],
}


def run(q):
    open_browser(q)
    q.step("The start page: the tab bar's Apps and the chat list are not in the tree")
    q.not_see(id="relay-tabbar-accessory", ocr=False, timeout=2)
    q.not_see(("Archived Chats", "Архив"), ocr=False, timeout=1)
    q.shot("start-page-tree")
    open_tabs(q)
    q.step("The overview: the bar under it is not in the tree")
    q.not_see(id="relay-browser-tabs", ocr=False, timeout=2)
    q.not_see(id="relay-tabbar-accessory", ocr=False, timeout=1)
    q.shot("overview-tree")
    q.tap(id="relay-tab-overview-done")
