"""A card the bot just posted shows in the band, even when the band is full; seen, it follows relevance again.

QA 2026-12-14 (H13, HUB-015; owner decision, SPEC §4 «Hub composition: new cards»): with the budget full of cards
shown before, a new card went behind «1 more»."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import card_id, fold_band, open_band, post, start  # noqa: E402

META = {
    "id": "hub/new-card-past-budget",
    "title": "A new card shows even with the band full",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F5"],
    "tags": ["hub", "regression"],
    "bugs": ["HUB-015"],
    "surfaces": ["relay-hub-card-"],
}


def run(q):
    start(q, "qa-m1", "qa-m2", "qa-m3")
    q.flow_begin("HUB-F5", "the band is full, the bot posts one more")
    open_band(q)
    for slug in ("qa-m1", "qa-m2", "qa-m3"):
        q.see(id=card_id(slug), timeout=4)
    q.step("Look at the band for a few seconds (the cards are seen)")
    q.seed("wait", seconds=2.5)
    fold_band(q)
    q.step("The bot posts QA New")
    post(q, "qa-new")
    q.seed("wait", seconds=2.0)
    open_band(q)
    q.see(id=card_id("qa-new"), timeout=6)
    q.shot("band-new-card")
