"""Muting the only bot from a card's menu keeps the Hub reachable: the footer offers Unmute, and Unmute brings the
cards back.

QA 2026-12-14 (H10, HUB-012, blocker): with no card left the whole Hub vanished (no band, no pull, no panel), so the
footer's «1 bot muted · Unmute», the only Unmute, was unreachable for good."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import BOT_NAME, card_id, menu_tap, open_band, start  # noqa: E402

META = {
    "id": "hub/mute-only-bot",
    "title": "Mute the only bot, then Unmute from the footer",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F6"],
    "tags": ["hub", "regression"],
    "bugs": ["HUB-012"],
    "surfaces": ["relay-hub-card-", "relay-hub-inline-footer"],
}


def run(q):
    start(q, "qa-a")
    q.flow_begin("HUB-F6", "mute the only bot, unmute it")
    open_band(q)
    q.long_press(None, id=card_id("qa-a"), hold=1.0)
    # In Russian the row wraps («Заглушить Agent» / «Browser»): match its first words
    menu_tap(q, "Mute " + BOT_NAME, "Заглушить Agent")
    q.step("The card goes; the footer stays with the muted bot")
    q.not_see(id=card_id("qa-a"), timeout=4)
    q.see(id="relay-hub-inline-footer", timeout=6)
    q.shot("band-muted-footer")
    q.tap(id="relay-hub-inline-footer")
    menu_tap(q, "Unmute " + BOT_NAME, "Включить Agent")  # the footer also says «Включить»
    q.step("The bot's card is back (the band folds after Unmute: HUB-019, a minor still open in rc-1: reopen it)")
    q.see(id="relay-hub-hint", timeout=8)
    if not q.find(id=card_id("qa-a")):
        open_band(q)
    q.see(id=card_id("qa-a"), timeout=10)
    q.check(not q.seed("hub_list").get("muted"), "the server has the bot unmuted")
