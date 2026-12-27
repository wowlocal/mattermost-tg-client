"""A card the bot posts while the band shows joins it at once.

QA 2026-12-14 (H5, HUB-008): the new card stayed out of the open band (and out of «N more») until the band was
folded and pulled again; the bot said «added to your Hub» and the band showed nothing new."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import card_id, open_band, post, start  # noqa: E402

META = {
    "id": "hub/card-joins-open-band",
    "title": "A card posted while the band shows joins it",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F4"],
    "tags": ["hub", "regression", "ipad"],
    "bugs": ["HUB-008"],
    "surfaces": ["relay-hub-card-"],
}


def run(q):
    start(q, "qa-a")
    q.flow_begin("HUB-F4", "the bot posts while the band shows")
    open_band(q)
    q.see(id=card_id("qa-a"))
    q.step("The bot posts QA Beta while the band is open")
    post(q, "qa-b")
    q.see(id=card_id("qa-b"), timeout=10)
    q.see(id=card_id("qa-a"), timeout=2)
    q.shot("band-joined")
