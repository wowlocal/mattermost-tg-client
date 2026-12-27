"""iOS: a long list card of places with a route per row (rc-4 row links), as the real model posted it: pages and a
row tap. Lane rc-fresh (the scenario logs its person in and out again)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import open_bot_dm  # noqa: E402
from _rc4_templates import run_row_links  # noqa: E402
from rc4_new_templates import login  # noqa: E402

META = {
    "id": "widgets/rc4-row-links",
    "title": "rc-4: a list card of places, a route per row, paged inside the card (iOS)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["ROWS-1", "ROWS-2"],
    "tags": ["widgets", "rc4"],
    "run_on": {"device": ["rc-fresh"]},
}


def run(q):
    username = login(q)
    try:
        open_bot_dm(q)
        run_row_links(q)
    finally:
        q.back()
        q.setup("logout", username=username)
