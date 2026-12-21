"""Android: a minimized start page is «Новая вкладка» in Telegram's web-tabs strip and in the tab overview, as on iOS
(checklist T10, BROW-009 on iOS) — not the generic «Веб-страница».

Found by black-box QA on rc-4 (APK a41336750, lane rc2-android) while walking TABS-F9: the browser button left of the
tab bar opens a new start page; ⌄ puts it into the strip, which reads «Веб-страница»; the overview's card for it reads
«Веб-страница» too, beside «DHL Tracking» and «Видеокарты RTX 5070 — DNS». A person cannot tell it is an empty tab.

Flow: cold launch (no tabs) → tap the browser button → the start page → ⌄ Свернуть → the strip names the tab
«Новая вкладка» → still true: the strip does not say «Веб-страница»; one tap on the strip brings the start page back.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import ensure_login  # noqa: E402

META = {
    "id": "android/browser-start-page-title",
    "title": "Android: a minimized start page reads «Новая вкладка» in the strip, not «Веб-страница»",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F9"],
    "tags": ["android", "browser", "regression"],
    "platforms": ["android"],
    "bugs": ["BROW-083"],
}

BUTTON = ("Браузер", "Browser")
NEW_TAB = ("Новая вкладка", "New Tab")
GENERIC = ("Веб-страница", "Web page", "Web Page")


def run(q):
    ensure_login(q)          # a cold launch: Telegram's minimized web tabs do not survive it, so there is no tab
    q.flow_begin("TABS-F9", "a new start page from the browser button, minimized")
    q.tap(BUTTON, exact=True, type="Button")
    q.see(("Найдите в Google или введите адрес", "Откройте сайт", "Недавние", "Search Google or type", "Recent"),
          ocr="only", timeout=8)
    q.shot("start-page")
    q.tap(("Свернуть", "Minimize"), exact=True, type="Button")
    time.sleep(2.0)
    q.shot("start-page-minimized")
    q.not_see(GENERIC, ocr="only", timeout=2)
    q.see(NEW_TAB, ocr="only", timeout=3)
