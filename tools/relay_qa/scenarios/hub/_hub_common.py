"""Hub, Apps and drawer helpers for the relay_qa scenarios (QA 2026-12-14, relay/qa-hub).

The bot's side (cards, apps) is seeded on the mini before a run with `~/relay-builds/qa/hub/hb` (the scripted bot,
tools/relay-hub-bot.py) or the real bot (`dm.py`); scenarios only drive the device."""


def open_band(q):
    """The chat list's Hub band through the title hint (a real tap; the pull is covered by the nav smoke)."""
    q.step("Tap the title hint: the Hub band shows")
    q.tap(id="relay-hub-hint")
    q.see(id="relay-hub-card-*", timeout=6)


def first_card(q):
    cards = q.find(id="relay-hub-card-*")
    if not cards:
        q.fail("no Hub card on screen")
    return cards[0]
