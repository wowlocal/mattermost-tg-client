"""Hub, Apps and drawer helpers for the relay_qa scenarios (QA 2026-12-14, relay/qa-hub).

The bot's side (cards, apps) is seeded on the mini before a run with `~/relay-builds/qa/hub/hb` (the scripted bot,
tools/relay-hub-bot.py) or the real bot (`dm.py`); scenarios only drive the device."""


def open_band(q):
    """The chat list's Hub band, revealed by a real pull (the list scrolled to its top first by the Chats tab)."""
    q.step("Pull the chat list down past its top: the Hub band shows")
    q.swipe("down", at=(0.5, 0.38), distance=0.32)
    q.see(id="relay-hub-card-*", timeout=6)


def first_card(q):
    cards = q.find(id="relay-hub-card-*")
    if not cards:
        q.fail("no Hub card on screen")
    return cards[0]
