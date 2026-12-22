"""A widget's link opens in Relay's in-app browser by default (the owner: widget links preferred the external browser).
The bot posts a `details` card with a link and no `open`; the person taps it and confirms: the page shows in Relay's
browser, Relay stays in front."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import dismiss_open_prompt, PAGE, close_browser, frontmost_is_relay, last_link, open_bot_dm, post_details, tap_link  # noqa: E402

META = {
    "id": "widgets/link-opens-in-app",
    "title": "A widget's link opens in Relay's in-app browser (no open: the default)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["LINK-F1"],
    "tags": ["widgets", "browser", "regression"],
    "bugs": [],
    "surfaces": ["relay-browser-address"],
}


def run(q):
    dismiss_open_prompt(q)
    open_bot_dm(q)
    q.step("The bot posts a details card with a link (SEED, no open)")
    title = post_details(q, "Open example")
    # The chat opens at its first unread message (Telegram's rule): down to the newest, as a person does.
    for _ in range(12):
        if q.find(title, ocr="only"):
            break
        q.swipe("up", at=(0.5, 0.55), distance=0.5, settle=0.8)
    q.see(title, ocr="only", timeout=25)
    q.flow_begin("LINK-F1", "tap the link, confirm: Relay's browser")
    tap_link(q, "Open example")
    q.see(id="relay-browser-address", timeout=12)
    q.see(PAGE, ocr="only", timeout=20)
    time.sleep(1.0)
    q.check(frontmost_is_relay(q), "Relay stays in front (not Safari)")
    q.shot("in-app-browser")
    link = last_link(q)
    q.check(link.get("opened") == "in_app" and link.get("url") == "https://example.com/",
            "Relay opened it in its browser: %s" % link)
    close_browser(q)
