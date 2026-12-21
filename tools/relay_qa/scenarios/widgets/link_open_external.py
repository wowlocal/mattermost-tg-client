"""A widget's link with open: external leaves Relay for the system browser (Safari on the simulator), the opt-in the
bot states when the person asked for their browser. Back in Relay afterwards."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import dismiss_open_prompt, back_to_relay, frontmost_is_relay, last_link, open_bot_dm, post_details, tap_link  # noqa: E402

META = {
    "id": "widgets/link-open-external",
    "title": "A widget's link with open: external opens the system browser",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["LINK-F2"],
    "tags": ["widgets", "browser"],
    "bugs": [],
}


def run(q):
    dismiss_open_prompt(q)
    open_bot_dm(q)
    q.step("The bot posts a details card with an external link (SEED, open: external)")
    title = post_details(q, "In Safari", open_mode="external")
    q.see(title, ocr="only", timeout=25)
    q.flow_begin("LINK-F2", "tap the link, confirm: the system browser")
    tap_link(q, "In Safari")
    time.sleep(4.0)
    q.check(not frontmost_is_relay(q), "Relay is no longer in front (the system browser took the link)")
    q.not_see(id="relay-browser-address", timeout=2)
    q.shot("system-browser")
    q.step("Back to Relay")
    back_to_relay(q)
    link = last_link(q)
    q.check(link.get("opened") == "external" and link.get("url") == "https://example.com/",
            "Relay handed it to the system browser, without the marker: %s" % link)
