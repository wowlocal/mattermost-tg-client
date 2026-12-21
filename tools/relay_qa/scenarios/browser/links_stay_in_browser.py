"""Links stay in Relay's browser instead of jumping to native apps (owner, 2026-12-21: «есть ссылки в браузере,
которые перебрасывают автоматом на нативное приложение … сделай приоритет на наш браузер»).

Fixture pages (`tools/relay_qa/fixtures/browser-stay`, served on the mini's 8903 —
`cd tools/relay_qa/fixtures/browser-stay && python3 -m http.server 8903 --bind 127.0.0.1` — and shared to Mojo by
`qa.py up`, devices.json `share_ports`): a link to
maps.apple.com (a universal link the simulator's Maps app claims) and a page that sends itself to `maps://` after
0.6 s. The person taps each: the browser must keep the page (its address bar on screen, the page's text), and Maps
must not come to the front.
"""
import time

from _common import bar, open_browser

META = {
    "id": "browser/links-stay-in-browser",
    "title": "A universal link and a page's app redirect stay in the browser",
    "spec": "docs/relay-browser-v2.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-084"],
    "surfaces": ["relay-browser-address"],
}

PAGE = "http://127.0.0.1:8903/stay.html"


def still_in_browser(q, what):
    time.sleep(3.0)
    q.check(bool(q.find(id="relay-browser-address")), "%s: the browser is gone (another app came to the front)" % what)


def run(q):
    open_browser(q)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.type(PAGE)
    q.key("return")
    q.see("Stay in the browser", ocr="only", timeout=15)
    q.shot("fixture")
    q.step("A link to maps.apple.com (a universal link of the Maps app)")
    q.tap_text("Apple Maps link")
    still_in_browser(q, "the maps.apple.com link")
    q.shot("universal-link-stayed")
    q.back()
    time.sleep(1.5)
    q.see("Stay in the browser", ocr="only", timeout=10)
    q.step("A page that sends itself to maps:// without a tap")
    q.tap_text("Page that redirects")
    q.see("STILL HERE", ocr="only", timeout=10)
    still_in_browser(q, "the page's redirect to maps://")
    q.see("STILL HERE", ocr="only", timeout=3)
    q.shot("app-redirect-stayed")
