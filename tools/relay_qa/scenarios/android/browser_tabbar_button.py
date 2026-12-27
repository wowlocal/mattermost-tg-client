"""Android, TABS-F9 (rc-4, the owner: «слева снизу где сейчас в таббаре кнопка с виталиком вставим кнопку для открытия
браузера»): the round button left of the tab bar is the person's browser. Long press: Telegram's menu «Новая вкладка»,
«Все вкладки» (and «Показать выдру» only while the otter is hidden). Tap with one tab of the person's: that tab.

Flow: long press → the menu, no «Показать выдру» → «Новая вкладка» → a page → Свернуть → tap the button → the same page
(still one web tab) → Свернуть → hide the otter (setting) → long press → «Показать выдру» → the otter is back.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "browser"))
from _android_otter import OTTER, chat_list, ensure_on, expect, otter, ui  # noqa: E402
from _android_sheet_common import FIRST, HEADER, URL  # noqa: E402

META = {
    "id": "android/browser-tabbar-button",
    "title": "Android: the tab bar's browser button opens the person's tab; its menu; «Показать выдру» while hidden",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F9", "OTTER-F8"],
    "tags": ["android", "browser", "otter", "regression"],
    "platforms": ["android"],
}

BUTTON = ("Browser", "Браузер")
NEW_TAB = ("New Tab", "Новая вкладка")
ALL_TABS = ("All Tabs", "Все вкладки")
SHOW_OTTER = ("Show Otter", "Показать выдру")


def button(q):
    """The button by its description, in the bar at the bottom (the Apps drawer's tile has the same word)."""
    q.screen()
    return [e for e in q.find(BUTTON, exact=True) if e.cy > q.screen_h * 0.8]


def run(q):
    chat_list(q)
    ensure_on(q)
    b = button(q)
    expect(q, bool(b), "no browser button left of the tab bar")
    q.flow_begin("TABS-F9", "long press: Telegram's menu")
    q.d.op("tap", x=b[0].cx, y=b[0].cy, hold=1.0)
    q.real_inputs += 1
    q.see(NEW_TAB, ocr="only", timeout=5)
    q.see(ALL_TABS, ocr="only", timeout=2)
    q.not_see(SHOW_OTTER, ocr="only", timeout=1.5)
    q.shot("button-menu")
    q.tap(NEW_TAB, ocr="only", timeout=4)
    time.sleep(1.5)
    q.tap_xy(HEADER[0], HEADER[1], "the browser's title (Telegram's WebActionBar opens the address field)")
    q.type(URL)
    q.key("return")
    if not q.wait_for(FIRST, ocr="only", exact=True, timeout=10):
        q.key("return")   # the on-screen keyboard came up as the key went (rc-4 lane): once more
    q.see(FIRST, ocr="only", exact=True, timeout=15)
    q.tap(("Minimize", "Свернуть"), exact=True)
    q.see(("Web tabs", "Веб-вкладки"), timeout=8)
    q.flow_begin("TABS-F9", "tap with one tab: that tab")
    b = button(q)
    q.tap_xy(b[0].cx, b[0].cy, "the tab bar's browser button")
    q.see(FIRST, ocr="only", exact=True, timeout=10)
    q.shot("button-one-tab")
    q.tap(("Minimize", "Свернуть"), exact=True)
    time.sleep(1.5)
    q.flow_begin("OTTER-F8", "the otter hidden: «Показать выдру» in the button's menu")
    ui(q, "ui_settings_set", id="relay.otter", value=False)
    time.sleep(6.0)
    q.not_see(id=OTTER, timeout=2)
    b = button(q)
    q.d.op("tap", x=b[0].cx, y=b[0].cy, hold=1.0)
    q.real_inputs += 1
    q.tap(SHOW_OTTER, ocr="only", timeout=5)
    time.sleep(1.5)
    expect(q, otter(q, timeout=6) is not None, "«Показать выдру» did not bring the otter back")
