"""BROW-084 kept a widget's own choice: a link the bot marked `open: "app"` leaves for the app, the same address without
it opens in Relay's browser. The dev bot posts two «details» cards with a maps.apple.com link (the simulator's Maps
claims it); the person taps each button and confirms Telegram's «Открыть эту ссылку?»."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "agent-control"))
from _qa_common import BOT, to_root  # noqa: E402

META = {
    "id": "browser/widget-link-open-app",
    "title": "A widget's link opens in Relay's browser, and in the app when the bot said open: app",
    "spec": "docs/relay-inline-widgets.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-084"],
    "surfaces": ["relay-browser-address"],
}

URL = "https://maps.apple.com/?q=Minsk"
OPEN = ("Open", "Открыть")


def press(q, title, link):
    q.seed("widget_template", name="details", caption="Минск виден на карте по ссылке ниже", data={
        "title": title, "rows": [{"label": "Город", "value": "Минск"}], "link": link})
    q.launch(settle=5.0)
    q.screen()
    to_root(q, "chats")
    q.tap_text(BOT, above=q.screen_h - 160)
    time.sleep(4.0)
    head = q.see(title, ocr="only", timeout=8)
    # The card's button is one row (~82 pt) under its title: a web button, by its place.
    q.tap_xy(head.cx, head.cy + 82, "the card's button")
    if q.wait_for(URL, ocr="only", timeout=5):
        q.tap_text(OPEN, exact=True)
    time.sleep(6.0)


def run(q):
    press(q, "Место в браузере", {"label": "Показать", "url": URL})
    q.shot("default-link")
    q.check(bool(q.find(id="relay-browser-address")), "the default link did not open in Relay's browser")
    press(q, "Место в Картах", {"label": "Показать", "url": URL, "open": "app"})
    q.shot("open-app-link")
    here = bool(q.find(id="relay-browser-address")) or bool(q.find(id="relay-otter")) or bool(q.find(BOT, ocr="only"))
    q.check(not here, "the link with open: app stayed in Relay")
    if q.find(("Don’t Allow", "Запретить"), ocr="only"):
        q.tap_text(("Don’t Allow", "Запретить"))
    q.launch(settle=4.0)
