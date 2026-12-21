"""A Hub card's web link opens in Relay's in-app browser (link {url}, the default), and one with open: external leaves
Relay (the bot plugin carries it in the URL's marker, so this works with the dev server's plugin before 0.23)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "hub"))
from _hub_common import card_id, open_band, reveal_card, start  # noqa: E402
from _links_common import dismiss_open_prompt, back_to_relay, PAGE, URL, close_browser, frontmost_is_relay  # noqa: E402

META = {
    "id": "widgets/hub-tile-link",
    "title": "A Hub card's link opens in Relay's browser; open: external opens the system browser",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F2a"],
    "tags": ["hub", "widgets", "browser"],
    "bugs": [],
    "surfaces": ["relay-hub-card-", "relay-browser-address"],
}


def run(q):
    dismiss_open_prompt(q)
    start(q)
    q.step("The bot posts two cards: a web link, and one opted out to the system browser (SEED)")
    q.seed("hub_post", slug="qa-a", title="QA Alpha", size="s", sizes=["s"], fields={"value": "WEB"},
           visual={"icon": "🌐"}, link={"url": URL})
    q.seed("hub_post", slug="qa-b", title="QA Beta", size="s", sizes=["s"], fields={"value": "EXT"},
           visual={"icon": "🧭"}, link={"url": URL, "open": "external"})
    q.launch()
    q.flow_begin("HUB-F2a", "tap the web card: Relay's browser")
    open_band(q)
    reveal_card(q, "qa-a")
    q.tap(id=card_id("qa-a"), timeout=8)
    q.see(id="relay-browser-address", timeout=12)
    q.see(PAGE, ocr="only", timeout=20)
    q.check(frontmost_is_relay(q), "Relay stays in front")
    q.shot("hub-in-app")
    close_browser(q)
    q.step("Tap the external card: the system browser")
    open_band(q)
    reveal_card(q, "qa-b")
    q.tap(id=card_id("qa-b"), timeout=8)
    time.sleep(4.0)
    q.check(not frontmost_is_relay(q), "Relay is no longer in front (the system browser took the link)")
    q.shot("hub-external")
    back_to_relay(q)
