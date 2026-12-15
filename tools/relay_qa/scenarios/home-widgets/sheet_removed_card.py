"""The add sheet for a card the bot has removed does not walk the person through adding it.

Found 2026-12-15 on rc-2 8c72977c07: the «На экран «Домой»» button under an older announcement (the card since
removed) opens the sheet with «Виджет удалён», «Виджет не найден: возможно, бот его удалил», and still the four steps
to add it and «Понятно» — the person is told how to add a widget that cannot show anything."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import open_bot_chat, post_card, reset_cards, tap_newest_add_button, wait_catalog  # noqa: E402

META = {
    "id": "home-widgets/sheet-removed-card",
    "title": "The add sheet of a removed card shows no add steps",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F9"],
    "tags": ["home-widgets", "regression"],
    "bugs": ["HOME-SHEET-REMOVED"],
    "surfaces": ["relay-home-sheet"],
    "run_on": {"device": ["hw"]},
}


def run(q):
    reset_cards(q)
    post_card(q, "gone", "Старая карточка", "stat", {"value": "1"}, "🗑")
    q.launch()
    q.check(wait_catalog(q, "gone"), "Relay has the card")
    q.seed("home_remove", slug="gone")
    q.seed("wait", seconds=3)
    q.flow_begin("HOME-F9", "the button under the removed card's announcement")
    open_bot_chat(q)
    tap_newest_add_button(q, "Старая карточка")
    q.see(id="relay-home-sheet", timeout=8)
    q.see(("Виджет удалён", "Widget deleted"), ocr="only", timeout=8)
    q.shot("sheet-removed")
    q.not_see("1. ", ocr="only", timeout=2)
    q.tap(id="relay-home-sheet-done")
