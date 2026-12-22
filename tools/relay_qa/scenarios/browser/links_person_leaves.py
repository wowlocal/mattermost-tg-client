"""The other half of BROW-084: links stay in Relay's browser, but the person's own tap on a link to an app still leaves,
and links that open a new window or a page's own late redirect do not.

Fixture `fixtures/browser-stay/leave.html` on 8903 (see links_stay_in_browser). Simulators have Maps and Messages, no
Mail and no Phone: `maps://` and `sms:` prove the leaving; mailto: and tel: must at least keep the page alive."""
import time

from _common import bar, open_browser

META = {
    "id": "browser/links-person-leaves",
    "title": "The person's tap on an app link leaves for the app; new windows and a late redirect stay",
    "spec": "docs/relay-browser-v2.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-084"],
    "surfaces": ["relay-browser-address"],
}

PAGE = "http://127.0.0.1:8903/leave.html"
TITLE = "Person's own taps"


def in_browser(q):
    return bool(q.find(id="relay-browser-address"))


def open_page(q):
    open_browser(q)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.type(PAGE)
    q.key("return")
    q.see("page alive", ocr="only", timeout=15)


def run(q):
    open_page(q)
    for text in ("Blank window", "Script window"):
        q.step("%s: maps.apple.com in a new window" % text)
        q.tap_text(text)
        time.sleep(4.0)
        q.check(in_browser(q), "%s: the browser is gone (Maps came to the front)" % text)
        q.shot(text.lower().replace(" ", "-"))
        q.launch(settle=5.0)
        open_page(q)
    q.step("The page sends itself to maps:// 3.5 s after the tap")
    q.tap_text("Late redirect")
    time.sleep(6.0)
    q.check(in_browser(q), "the late redirect to maps:// left the browser")
    q.see("page alive", ocr="only", timeout=3)
    for text in ("Mail somebody", "Call a phone"):
        q.tap_text(text)
        time.sleep(2.5)
        q.shot(text.lower().replace(" ", "-"))
        q.see("page alive", ocr="only", timeout=4)
    for text in ("Write an SMS", "Scheme maps"):
        q.step("%s: the person's own tap leaves" % text)
        q.tap_text(text)
        time.sleep(4.0)
        q.check(not in_browser(q), "%s: nothing opened, the browser is still in front" % text)
        q.shot(text.lower().replace(" ", "-"))
        # A first launch of Maps asks for the location: the system's alert would lie over Relay too.
        if q.find(("Don’t Allow", "Запретить"), ocr="only"):
            q.tap_text(("Don’t Allow", "Запретить"))
            time.sleep(1.0)
        q.launch(settle=5.0)
        if text == "Write an SMS":
            open_page(q)
