"""Every card in the band opens what the bot linked (its DM by default), and the band keeps its cards.

Control coverage: the fixed seed set (scenarios/hub/_hub_common.py) is every card any Hub scenario shows."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import BOT_NAME, SLUGS_M, SLUGS_S, TITLES, card_id, fold_band, open_band, reveal_card, start  # noqa: E402

META = {
    "id": "hub/cards-open",
    "title": "Each Hub card opens its link; the band keeps its cards",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F2"],
    "tags": ["hub", "regression", "ipad"],
    "bugs": [],
    "surfaces": ["relay-hub-card-"],
}


def run(q):
    slugs = SLUGS_S + SLUGS_M
    start(q, *slugs)
    q.flow_begin("HUB-F2", "tap each card")
    for slug in slugs:
        open_band(q)
        q.step("Tap the card %s: the bot's chat opens" % TITLES[slug])
        reveal_card(q, slug)
        q.tap(id=card_id(slug), timeout=8)
        q.see(BOT_NAME, timeout=8)
        q.back()
        q.see(id="relay-hub-hint", timeout=6)
    open_band(q)
    for slug in slugs:
        reveal_card(q, slug)
        q.see(id=card_id(slug), timeout=4)
    q.shot("band-all-cards")
    fold_band(q)
