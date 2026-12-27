"""Hide a card for an hour, find it under «Hidden for Now» in the footer (Telegram's menu, the card's own picture)
and End Snooze brings it back.

QA 2026-12-14 (H11, HUB-013): Hidden for Now was a UIKit sheet with an empty placeholder for the card."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import TITLES, card_id, menu_tap, open_band, start  # noqa: E402

META = {
    "id": "hub/hide-then-show-now",
    "title": "Hide for Now, then End Snooze from the footer",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F7"],
    "tags": ["hub", "regression", "parity"],
    "bugs": ["HUB-013"],
    "surfaces": ["relay-hub-card-", "relay-hub-inline-footer"],
}


def run(q):
    start(q, "qa-a", "qa-b")
    q.flow_begin("HUB-F7", "hide a card, show it again")
    open_band(q)
    q.long_press(None, id=card_id("qa-b"), hold=1.0)
    menu_tap(q, "Hide for Now", "Скрыть на время")
    menu_tap(q, "1 Hour", "На 1 час")
    q.not_see(id=card_id("qa-b"), timeout=4)
    q.see(id=card_id("qa-a"), timeout=2)
    q.see(id="relay-hub-inline-footer", timeout=4)
    q.tap(id="relay-hub-inline-footer")
    q.step("The footer's menu lists the hidden card by its title")
    q.see(TITLES["qa-b"], ocr="only", timeout=4)
    q.shot("hidden-for-now-menu")
    q.tap_text(TITLES["qa-b"], timeout=4)
    menu_tap(q, "End Snooze", "Вернуть сейчас")
    q.see(id=card_id("qa-b"), timeout=8)
