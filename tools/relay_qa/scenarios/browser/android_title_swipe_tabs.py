"""Android: a sideways swipe on the browser's title walks the person's tabs (Telegram's tab bar holds the others).

Spec flow UI4-F10 (docs/relay-browser-ui-v4.md): DNS minimized into Telegram's tab bar, DHL open → swipe the title to
the right → the DNS browser opens → swipe its title to the left → DHL again → still true: one tab in the bar each time
(the browser left minimizes into it; nothing is closed).
"""
META = {
    "id": "browser/android-title-swipe-tabs",
    "title": "Android: swipe the browser title between tabs",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F10"],
    "tags": ["android", "browser"],
    "bugs": [],
    "platforms": ["android"],
}

TITLE = (205, 79)   # the browser's title in Telegram's WebActionBar (dp; it has no identifier)
MINIMIZE = (330, 79)


def open_browser(q):
    q.tap(("Приложения", "Apps"))   # its label carries the new-apps count («Приложения, новых или обновлённых: 1»)
    q.tap(("Браузер", "Browser"), exact=True)
    q.see(("Назад", "Go back"), exact=True, ocr=False, timeout=10)


def go(q, url, expect):
    q.tap_xy(TITLE[0], TITLE[1], "the title opens the address field")
    q.type(url)
    q.key("return")
    q.see(expect, ocr="only", timeout=15)


def run(q):
    q.flow_begin("UI4-F10", "DNS in the tab bar, DHL open; swipe the title")
    q.see(("All Chats", "Все чаты"), timeout=20)
    open_browser(q)
    go(q, "http://127.0.0.1:8895/dns.html", "RTX 5070")
    q.wait_for("В корзину", ocr="only", timeout=4)
    import time
    time.sleep(1.5)   # the address field's close animation swallows a tap right after the page loads
    q.tap_xy(MINIMIZE[0], MINIMIZE[1], "⌄ minimizes into the tab bar")
    q.not_see("В корзину", ocr="only", timeout=8)   # the page left; its title waits in the tab bar
    q.see("Видеокарты", ocr="only", timeout=8)
    open_browser(q)
    go(q, "http://localhost:8895/dhl.html", "In transit")
    q.shot("dhl-with-dns-in-tab-bar")
    q.step("Swipe the title to the right")
    q.swipe("right", at=(150, 79), distance=0.55, settle=3.0)
    q.see("В корзину", ocr="only", timeout=10)
    q.see("DHL Tracking", ocr="only", timeout=4)   # DHL now waits in the tab bar
    q.shot("dns-after-swipe")
    q.step("Swipe the title to the left")
    q.swipe("left", at=(300, 79), distance=0.6, settle=3.0)
    q.see("In transit", ocr="only", timeout=10)
    q.see("Видеокарты", ocr="only", timeout=4)
    q.shot("dhl-after-swipe-back")
