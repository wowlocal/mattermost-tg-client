"""Android: links tapped in Relay's browser stay in it; a widget link with `open: "app"` still opens the app (BROW-084).

Fixtures: fixtures/browser-stay-android on the emulator's 127.0.0.1:8904 (`python3 -m http.server 8904` on Mojo and
`adb reverse tcp:8904 tcp:8904`). The emulator has the YouTube app, which claims www.youtube.com and vnd.youtube:.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import ensure_login  # noqa: E402
from widget_links import card, confirm, in_relay, open_bot_chat, tap_card_link  # noqa: E402

META = {
    "id": "android/links-stay-in-browser",
    "title": "Android: a claimed site and a page's app redirect stay in the browser; open: app opens the app",
    "spec": "docs/relay-inline-widgets.md",
    "flows": [],
    "tags": ["android", "browser", "links", "regression"],
    "platforms": ["android"],
    "bugs": ["BROW-084"],
    "run_on": {"device": ["rc2-android"]},
}

PAGE = "http://127.0.0.1:8904/stay.html"
TITLE = (205, 79)


def go(q):
    q.tap_xy(TITLE[0], TITLE[1], "the title opens the address field")
    q.type(PAGE)
    time.sleep(1.0)
    q.key("return")
    q.see("Stay in the browser", ocr="only", timeout=15)
    time.sleep(1.5)


def stayed(q, what):
    q.check(bool(q.find(("Свернуть", "Minimize"), exact=True, type="Button")), what + ": Relay's browser is on screen")


def run(q):
    ensure_login(q)
    q.tap(("Браузер", "Browser"), exact=True, type="Button")
    time.sleep(2.5)
    go(q)
    q.step("A tapped link to a site the YouTube app claims")
    q.tap_text("Claimed site link")
    time.sleep(7)
    stayed(q, "the claimed link")
    q.see("youtube.com", ocr="only", timeout=8)
    q.shot("claimed-link-stayed")
    go(q)
    q.step("A page that sends itself to vnd.youtube:")
    q.tap_text("Page to scheme")
    time.sleep(6)
    q.see("STILL HERE", ocr="only", timeout=5)
    stayed(q, "the page's jump to an app scheme")
    q.shot("scheme-jump-stayed")
    go(q)
    q.step("A page that sends itself to intent:// with a web fallback")
    q.tap_text("Page to intent")
    q.see("FALLBACK PAGE", ocr="only", timeout=10)
    stayed(q, "the page's intent")
    q.shot("intent-fallback")
    q.step("A widget link with open: app")
    card(q, "Open in app", "app")
    open_bot_chat(q)
    tap_card_link(q, "Open in app")
    confirm(q)
    q.check(not in_relay(q), "the YouTube app took the widget's open: app link")
    q.shot("widget-open-app")
    q.launch()
