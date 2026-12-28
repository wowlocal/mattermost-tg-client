"""A swipe down over the browser's ⋯ menu closes it for good (rc-1 QA).

Found on a2f961a130: ⋯ → the menu is up → swipe down from the top of the screen: the menu slides below the screen's
edge (its top corner stays visible over the bar) but never goes; a full-screen «Dismiss Context Menu» layer stays and
eats the next tap. Telegram's context menus close on such a swipe.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, open_browser  # noqa: E402

META = {
    "id": "browser/menu-swipe-dismiss",
    "title": "Swiping the ⋯ menu away leaves no ghost layer",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["N7"],
    "tags": ["browser", "regression", "ipad"],
    "bugs": ["BROW-055"],
    "surfaces": ["relay-browser-menu"],
}


def run(q):
    q.flow_begin("N7", "⋯ menu, then swipe down")
    open_browser(q)
    bar(q, "relay-browser-menu", "Menu", "Меню")
    # The phone's ⋯ (Relay's) has «Найти на странице»; the iPad keeps Telegram's own ⋯ («Поиск»); both have «Обновить».
    q.see(("Find on Page", "Найти на странице", "Reload", "Обновить"), ocr="only", timeout=4)
    q.step("Swipe down from the top of the screen")
    q.swipe("down", at=(0.5, 0.08), distance=0.65)
    time.sleep(1.5)
    q.shot("after-swipe")
    # The menu either went (a long menu dragged below the screen closes: BROW-055) or is still fully there (a short menu
    # does not scroll, as the iPad's Telegram ⋯: a tap outside closes it as any Telegram menu). Never its dismiss layer
    # over a menu that is gone from sight.
    if q.find(("Dismiss Context Menu", "Закрыть контекстное меню"), ocr=False):
        rows = q.find(("Find on Page", "Найти на странице", "Reload", "Обновить"), ocr="only")
        q.check(bool(rows) and all(r.y + r.h < q.screen_h - 4 for r in rows),
                "the menu's dismiss layer stays while the menu is off screen (BROW-055)")
        q.tap_xy(q.screen_w * 0.3, q.screen_h * 0.6, "outside the menu (closes it)")
        time.sleep(1.0)
        q.not_see(("Dismiss Context Menu", "Закрыть контекстное меню"), timeout=2, ocr=False)
    q.step("The bar answers the next tap: ⧉ opens the overview")
    bar(q, "relay-browser-tabs", "Tabs", "Вкладки")
    q.see(id="relay-tab-overview", timeout=6)
