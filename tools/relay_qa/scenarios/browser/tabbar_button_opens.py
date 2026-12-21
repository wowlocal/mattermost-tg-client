"""TABS-F9 (rc-4, the owner: «слева снизу где сейчас в таббаре кнопка с виталиком вставим кнопку для открытия
браузера»): the round browser button left of the tab bar opens the person's browser where they left off: with no tab a
new start page, with one tab that tab, with several the tab overview. The agent's hidden pages are never «a tab».

Flow: close every tab of the person's (the overview from the button's menu, ✕ on each card) → tap the button → the
start page → open a page → ⌄ → tap the button → that page, still one tab → ⌄ → the menu's «Новая вкладка» → another page
→ ⌄ → tap the button → the overview with exactly two of the person's cards → «Готово».
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go  # noqa: E402

META = {
    "id": "browser/tabbar-button-opens",
    "title": "The tab bar's browser button: start page with no tab, the tab with one, the overview with several",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F9"],
    "tags": ["browser", "regression"],
    "surfaces": ["relay-browser-entry-tabbar", "relay-tab-overview"],
    # phones: it puts the page away with the bottom bar's minimize; the iPad's browser has ✕ in Telegram's top bar
    # instead (browser/back-forward-close); the iPad's tab-bar button is checked by browser/tabbar-button-menu
    "run_on": {"size": ["default", "small", "large"]},
}

BUTTON = "relay-browser-entry-tabbar"
NEW_TAB = ("New Tab", "Новая вкладка")
ALL_TABS = ("All Tabs", "Все вкладки")


def menu(q, row):
    q.long_press(id=BUTTON, hold=0.9)
    q.see(row, ocr="only", timeout=5)
    q.tap_text(row)   # OCR reads the row with its icon («+ Новая вкладка»)
    time.sleep(1.5)


def minimize(q):
    q.tap(id="relay-browser-minimize")
    time.sleep(1.5)
    q.see(id=BUTTON, timeout=6)


def close_every_tab(q):
    q.step("Close every tab of the person's (the overview from the button's menu)")
    menu(q, ALL_TABS)
    q.see(id="relay-tab-overview", timeout=6)
    for _ in range(12):
        closes = q.find(id="relay-tab-card-close-yours")
        if not closes:
            break
        q.tap_xy(closes[0].cx, closes[0].cy, "✕ of a tab (the cards share its identifier)")
        q.tapped_ids.add("relay-tab-card-close-yours")
        time.sleep(1.0)
    if q.find(id="relay-tab-overview-done"):
        q.tap(id="relay-tab-overview-done")
    time.sleep(1.5)
    # Closing the last card may leave a start page on screen: put it away (it is a new, empty tab otherwise).
    if q.find(id="relay-browser-start-page"):
        q.tap(id="relay-browser-minimize")
        time.sleep(1.2)
        menu(q, ALL_TABS)
        for _ in range(3):
            closes = q.find(id="relay-tab-card-close-yours")
            if not closes:
                break
            q.tap_xy(closes[0].cx, closes[0].cy, "✕ of the start page's card")
            time.sleep(1.0)
        if q.find(id="relay-tab-overview-done"):
            q.tap(id="relay-tab-overview-done")
        time.sleep(1.5)


def run(q):
    q.see(id=BUTTON, timeout=10)
    close_every_tab(q)
    q.flow_begin("TABS-F9", "no tab: the button opens a start page")
    q.tap(id=BUTTON)
    q.see(id="relay-browser-start-page", timeout=10)
    q.shot("button-no-tab-start-page")
    go(q, "dns.html", "RTX 5070")
    minimize(q)
    q.flow_begin("TABS-F9", "one tab: the button brings that tab back")
    q.tap(id=BUTTON)
    q.see("RTX 5070", ocr="only", timeout=10)
    tabs = q.see(id="relay-browser-tabs", timeout=6)
    q.check(any(d in (tabs.value or "") for d in ("1 ", "1 ")), "still one tab (⧉ says %r)" % tabs.value)
    q.shot("button-one-tab")
    minimize(q)
    q.flow_begin("TABS-F9", "the menu's «Новая вкладка», then several tabs: the button opens the overview")
    menu(q, NEW_TAB)
    q.see(id="relay-browser-start-page", timeout=10)
    go(q, "long.html", "Статья")
    minimize(q)
    q.tap(id=BUTTON)
    q.see(id="relay-tab-overview", timeout=8)
    cards = q.find(id="relay-tab-card-yours-open")
    q.log("the overview lists %d of the person's tabs" % len(cards))
    q.check(len(cards) == 2, "the overview lists exactly the two tabs (%d)" % len(cards))
    q.shot("button-several-tabs-overview")
    q.tap(id="relay-tab-overview-done")
    q.not_see(id="relay-tab-overview", timeout=4)
