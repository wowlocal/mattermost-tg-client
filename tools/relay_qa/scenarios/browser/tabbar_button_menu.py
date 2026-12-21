"""TABS-F9 (rc-4): the tab bar's browser button, long press: Telegram's context menu «Новая вкладка», «Все вкладки» and,
only while the otter is hidden, «Показать выдру» (the otter is the only agent entry; this is one way back to it).

Flow: otter on → long press → «Новая вкладка» and «Все вкладки», no «Показать выдру» → «Все вкладки» → the overview →
«Готово» → hide the otter (its own menu) → long press → «Показать выдру» → the otter is back.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "otter"))
from _otter_common import H, OTTER, expect, menu_open, otter, otter_state, reset, to_root  # noqa: E402

META = {
    "id": "browser/tabbar-button-menu",
    "title": "The tab bar's browser button's menu: new tab, all tabs, and «Показать выдру» while the otter is hidden",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F9", "OTTER-F8"],
    "tags": ["browser", "otter", "regression"],
    "surfaces": ["relay-browser-entry-tabbar"],
}

BUTTON = "relay-browser-entry-tabbar"
NEW_TAB = ("New Tab", "Новая вкладка")
ALL_TABS = ("All Tabs", "Все вкладки")
SHOW_OTTER = ("Show Otter", "Показать выдру")


def long_press_button(q):
    q.long_press(id=BUTTON, hold=0.9)
    q.see(NEW_TAB, ocr="only", timeout=5)


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    otter(q)
    q.flow_begin("TABS-F9", "long press with the otter on")
    long_press_button(q)
    q.see(ALL_TABS, ocr="only", timeout=3)
    q.not_see(SHOW_OTTER, ocr="only", timeout=1.5)
    q.shot("button-menu")
    q.tap_text(ALL_TABS, exact=True)
    q.see(id="relay-tab-overview", timeout=8)
    q.tap(id="relay-tab-overview-done")
    q.not_see(id="relay-tab-overview", timeout=4)
    q.flow_begin("OTTER-F8", "the otter hidden: «Показать выдру» in the button's menu brings it back")
    menu_open(q)
    q.tap_text(q.L("Hide Otter", "Скрыть выдру"))
    time.sleep(6.0)   # the toast goes
    q.not_see(id=OTTER, timeout=2)
    long_press_button(q)
    q.see(SHOW_OTTER, ocr="only", timeout=3)
    q.shot("button-menu-otter-hidden")
    q.tap_text(SHOW_OTTER, exact=True)
    time.sleep(1.5)
    otter(q)
    expect(q, otter_state(q).get("enabled") is True, "the setting is not on after «Показать выдру»")
    reset(q)
