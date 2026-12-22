"""iOS: Vladimir's new chat cards (rc-4) as the real model posted them — a live calculator, photo cards, a carousel —
on a QA lane whose person is signed in already (widgets/rc4-new-templates does the same on rc-fresh, logging its person
in and out). The steps are _rc4_templates.run_cards: the slider dragged (or its track tapped), the carousel swiped (or
its › tapped)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import open_bot_dm  # noqa: E402
from _rc4_templates import run_cards  # noqa: E402

META = {
    "id": "widgets/rc4-cards-lane",
    "title": "rc-4: the real model's calculator, photo cards and carousel draw and respond (iOS, QA lane)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["IW-F1", "IW-F2", "IW-F3"],
    "tags": ["widgets", "rc4"],
}


def run(q):
    q.launch()
    open_bot_dm(q)
    # The chat opens at its first unread message (Telegram's rule): to the newest first, so the new cards come into view.
    for _ in range(10):
        q.swipe("up", at=(0.5, 0.55), distance=0.5, settle=0.5)
    run_cards(q)
