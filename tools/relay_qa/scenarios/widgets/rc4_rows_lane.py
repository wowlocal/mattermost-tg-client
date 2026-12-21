"""iOS: a long list card of places with a route per row (rc-4 row links), paged inside the card, and a row's tap asking
«Open this link?», on a QA lane whose person is signed in already (widgets/rc4-row-links does the same on rc-fresh).
The steps are _rc4_templates.run_row_links."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import open_bot_dm  # noqa: E402
from _rc4_templates import run_row_links  # noqa: E402

META = {
    "id": "widgets/rc4-rows-lane",
    "title": "rc-4: a list card of places, a route per row, paged inside the card (iOS, QA lane)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["IW-F4", "IW-F5"],
    "tags": ["widgets", "rc4"],
}


def run(q):
    q.launch()
    open_bot_dm(q)
    run_row_links(q)
