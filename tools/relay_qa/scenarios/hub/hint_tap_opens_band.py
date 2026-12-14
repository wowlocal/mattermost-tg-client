"""A tap on the Hub hint (the bot avatars left of the chat list title) opens the band.

QA 2026-12-14 (H4): the tap did nothing, at the list's top and scrolled down: a title content view made after the hint
covered it in the header's hit test, and the hint took only 38 pt. Seed: at least one Hub card.
"""
META = {
    "id": "hub/hint-tap-opens-band",
    "title": "The Hub hint opens the band",
    "spec": "docs/relay-nav-activity-hub.md",
    "flows": ["HUB-F1"],
    "tags": ["hub", "regression"],
    "bugs": ["HUB-007"],
    "surfaces": ["relay-hub-hint"],
}


def run(q):
    q.flow_begin("HUB-F1", "hint tap")
    q.step("Scroll the chat list down: the band folds away")
    q.swipe("up", distance=0.5)
    q.not_see(id="relay-hub-card-*", timeout=3)
    q.tap(id="relay-hub-hint")
    q.see(id="relay-hub-card-*", timeout=5)
    q.shot("band-from-hint")
