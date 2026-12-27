"""Android: a long list card of places with a route per row (rc-4 row links), as the real model posted it: pages and
a row tap. Lane hw-android (selftest-android, emulator-5660)."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "widgets"))
from _rc4_templates import run_row_links  # noqa: E402

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import ensure_login  # noqa: E402

META = {
    "id": "android/rc4-row-links",
    "title": "rc-4: a list card of places, a route per row, paged inside the card (Android)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["ROWS-1", "ROWS-2"],
    "tags": ["android", "widgets", "rc4"],
    "platforms": ["android"],
    "run_on": {"device": ["hw-android", "rc2-android"]},
}


def run(q):
    ensure_login(q)
    q.tap_text("Agent Browser", exact=True, timeout=15)
    time.sleep(4)
    run_row_links(q)
