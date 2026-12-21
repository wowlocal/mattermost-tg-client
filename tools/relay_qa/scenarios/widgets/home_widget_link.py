"""A Home Screen widget whose card links to a web page opens it in Relay's in-app browser (the tap goes through
relay://home?key= → the card's link, the Hub's code path)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "home-widgets"))
from _hw_common import open_widget, place, start  # noqa: E402
from _links_common import dismiss_open_prompt, PAGE, URL, close_browser, frontmost_is_relay  # noqa: E402

META = {
    "id": "widgets/home-widget-link",
    "title": "A Home Screen widget's web link opens in Relay's in-app browser",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F-LINK"],
    "tags": ["home-widgets", "widgets", "browser"],
    "bugs": [],
}


def run(q):
    dismiss_open_prompt(q)
    start(q, [("qa-link", "QA Link", "note", {"text": "example.com"}, {"icon": "🌐"}, {"link": {"url": URL}})])
    place(q, "QA Link", "s")
    q.flow_begin("HOME-F-LINK", "tap the widget: Relay's browser with the page")
    open_widget(q)
    time.sleep(2.0)
    q.check(frontmost_is_relay(q), "Relay is in front after the tap")
    q.see(id="relay-browser-address", timeout=15)
    q.see(PAGE, ocr="only", timeout=20)
    q.shot("home-in-app")
    close_browser(q)
