"""Touch and hold ⧉: «Новая вкладка» opens a start page beside the page (Safari's tab button menu).

Spec flow UI4-F6 (docs/relay-browser-ui-v4.md): a page is open → hold ⧉ → Telegram's context menu → «Новая вкладка» →
sees a start page → still true: ⧉ lists exactly one tab more and the earlier page is still listed.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, menu_row, only_this_tab, open_tabs, own_tabs  # noqa: E402

META = {
    "id": "browser/tabs-hold-new-tab",
    "title": "Hold ⧉ → New Tab",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F6"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser"],
    "bugs": [],
    "surfaces": ["relay-browser-", "relay-tab-"],
}


def run(q):
    q.flow_begin("UI4-F6", "a page; hold ⧉ → New Tab")
    only_this_tab(q)
    go(q, "dns.html", "RTX 5070")
    before = own_tabs(q)
    q.step("Touch and hold ⧉")
    q.long_press(id="relay-browser-tabs", hold=1.0)
    q.see(("Новая вкладка", "New Tab"), ocr="only", timeout=6)
    menu_row(q, "Закрыть вкладку", "Close Tab", timeout=3)
    q.shot("tabs-menu")
    q.tap_text(("Новая вкладка", "New Tab"))
    q.see(id="relay-browser-start-page", timeout=10)
    q.shot("new-tab-from-menu")
    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", +1, "New Tab adds exactly one tab")
    q.see(("Видеокарты", "RTX 5070", "127.0.0.1"), type="Button", ocr=False)
    q.tap(id="relay-tab-overview-done")
