"""Touch and hold ⧉: «Закрыть вкладку» closes this tab; «Открыть закрытую вкладку» brings it back.

Spec flow UI4-F7 (docs/relay-browser-ui-v4.md): two tabs, DHL on screen → hold ⧉ → «Закрыть вкладку» → DHL is gone →
open the browser again, hold ⧉ → «Открыть закрытую вкладку» → sees DHL → still true: the close removed exactly one tab
and the reopen added exactly one; DNS stayed a tab throughout.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import menu_row, open_browser, open_tabs, own_tabs, two_tabs  # noqa: E402

META = {
    "id": "browser/tabs-hold-close-reopen",
    "title": "Hold ⧉ → Close Tab, then Reopen Closed Tab",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F7"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser"],
    "bugs": [],
    "surfaces": ["relay-browser-", "relay-tab-"],
}


def run(q):
    q.flow_begin("UI4-F7", "two tabs; hold ⧉ → Close Tab, then Reopen")
    two_tabs(q)
    before = own_tabs(q)
    q.step("Hold ⧉ → «Закрыть вкладку»")
    q.long_press(id="relay-browser-tabs", hold=1.0)
    label, exact = menu_row(q, "Закрыть вкладку", "Close Tab")
    q.tap_text(label, exact=exact)
    q.not_see(id="relay-browser-address", timeout=6)
    q.shot("tab-closed")
    q.step("Open the browser again: hold ⧉ → «Открыть закрытую вкладку»")
    open_browser(q)
    middle = own_tabs(q)
    # The browser tile's start page is one tab more; DHL is one less.
    q.expect_delta(before, middle, "relay-tab-card-yours", 0, "DHL closed (−1), the Browser tile's start page opened (+1)")
    q.long_press(id="relay-browser-tabs", hold=1.0)
    label, exact = menu_row(q, "Открыть закрытую", "Reopen Closed")
    q.shot("tabs-menu-reopen")
    q.tap_text(label, exact=exact)
    q.see("DHL", ocr="only", timeout=12)
    q.shot("tab-reopened")
    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(middle, after, "relay-tab-card-yours", +1, "Reopen adds exactly one tab")
    q.see(("Видеокарты", "RTX 5070", "127.0.0.1"), type="Button", ocr=False)
    q.tap(id="relay-tab-overview-done")
