"""HOME-F1 — the first widget, the usual way: the bot posts a home card with the chat button → the person taps the
button → the sheet (a medium preview, the steps) → «Понятно» → Home Screen: Edit → Add Widget → Relay → medium →
Add → Edit Widget → «Виджет» → the card (the P0 step: the default trick was dropped) → the widget shows the card.
Still true: one widget placed; the Hub has no new card; the footer reads «Обновлено в HH:MM» with the post's time."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, tap_newest_add_button, add_widget, configure, open_bot_chat, pick, post_card, relay_state, remove_all, \
    reset_cards, to_page, wait_catalog, widget_sees, widgets  # noqa: E402

META = {
    "id": "home-widgets/first-widget",
    "title": "First widget: chat button → sheet → gallery → Edit Widget → the card",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F1"],
    "tags": ["home-widgets", "smoke", "ipad"],
    "surfaces": ["relay-home-sheet"],
}


def run(q):
    reset_cards(q)
    remove_all(q)
    hub_before = q.seed("hub_list")["slugs"]
    q.flow_begin("HOME-F1", "the bot posts «Посылка DHL» and replies with the button")
    t0 = time.strftime("%H:%M")
    posted = post_card(q, "parcel", "Посылка DHL", "progress", PARCEL, visual="📦")
    stamps = ["Обновлено в %s" % t for t in {t0, time.strftime("%H:%M")}]
    q.check(bool(posted.get("post_id")), "the bot's post carries the announcement (post %s)" % posted.get("post_id"))
    q.launch()
    q.check(wait_catalog(q, "parcel"), "Relay has the card for the widgets")
    open_bot_chat(q)
    q.step("Tap «На экран «Домой»» under the bot's message")
    tap_newest_add_button(q, "Посылка DHL")
    q.see(id="relay-home-sheet", timeout=8)
    prev = q.see(id="relay-home-sheet-preview-m")
    for _ in range(10):                     # the preview's label arrives with its content
        if prev.label:
            break
        time.sleep(0.5)
        prev = q.see(id="relay-home-sheet-preview-m")
    q.check("Посылка DHL" in prev.label and "В пути" in prev.label and "67%" in prev.label,
            "the sheet previews the medium widget: %r" % prev.label)
    # Each step by its number or its words: OCR drops a lone «3.» now and then, with the step in full view.
    for n in ("1.", "2.", ("3.", "Найдите Relay", "Find Relay"), ("4.", "Удерживайте новый виджет", "hold the new widget")):
        q.see(n, ocr="only", timeout=3)
    q.see(q.L("Edit", "Изменить"), ocr="only")
    q.shot("sheet")
    q.tap(id="relay-home-sheet-done")
    q.not_see(id="relay-home-sheet", timeout=3)

    q.step("Home Screen: add a medium Relay widget from the gallery")
    to_page(q, 2)
    add_widget(q, "m")
    q.shot("unconfigured")
    q.step("Edit Widget → «Виджет» → «Посылка DHL»")
    rows = configure(q, 0, "Посылка DHL")
    joined = " | ".join(r.label for r in rows)
    q.check("Посылка DHL" in joined and "Agent Browser" in joined, "the picker lists the card with its bot: %r" % joined[:200])
    pick(q, "Посылка DHL")
    to_page(q, 2)
    widget_sees(q, "Посылка DHL")
    widget_sees(q, "В пути")
    widget_sees(q, "67%")
    widget_sees(q, stamps)
    q.shot("placed-medium")

    q.step("Still true: one widget, no Hub card, Relay knows it is placed")
    q.check(len(widgets(q)) == 1, "one Relay widget on the page")
    q.check(q.seed("hub_list")["slugs"] == hub_before, "the bot's Hub cards did not change (%s)" % hub_before)
    q.launch()
    placed = relay_state(q).get("placed", [])
    q.check(any(k.endswith(".parcel") for k in placed), "the extension recorded the placed card: %s" % placed)
    q.not_see(id="relay-hub-card-*", timeout=2)
