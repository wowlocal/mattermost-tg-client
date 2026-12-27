"""A tap on the Hub hint (the bot avatars left of the chat list title) opens the band.

QA 2026-12-14 (H4): the tap did nothing, at the list's top and scrolled down: a title content view made after the hint
covered it in the header's hit test, and the hint took only 38 pt. Seed: at least one Hub card.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import card_id, start  # noqa: E402

META = {
    "id": "hub/hint-tap-opens-band",
    "title": "The Hub hint opens the band",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F1"],
    "tags": ["hub", "regression", "ipad"],
    "bugs": ["HUB-007", "HUB-021"],
    "surfaces": ["relay-hub-hint"],
}


def run(q):
    start(q, "qa-a")
    q.flow_begin("HUB-F1", "hint tap")
    q.step("Scroll the chat list down: the band folds away")
    q.swipe("up", distance=0.5)
    q.not_see(id="relay-hub-card-*", timeout=3)
    q.tap(id="relay-hub-hint")
    q.see(id=card_id("qa-a"), timeout=8)
    q.shot("band-from-hint")
