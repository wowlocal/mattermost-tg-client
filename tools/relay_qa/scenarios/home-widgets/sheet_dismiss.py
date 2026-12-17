"""HOME-F15 — the «На экран «Домой»» entries (v1: the chat button and Settings › Home Screen Widgets; the Hub and Apps
menu entries are P2b / not in v1 per «Testability») → the sheet → a swipe down dismisses it, nothing placed, nothing
changed (the server's card, Relay's placed keys)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, tap_newest_add_button, open_bot_chat, relay_state, server_card, start, to_page, widgets  # noqa: E402

META = {
    "id": "home-widgets/sheet-dismiss",
    "title": "The add sheet from Settings and from the chat: swipe down and «Закрыть» change nothing",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F15"],
    "tags": ["home-widgets"],
    "surfaces": ["relay-home-sheet"],
    "run_on": {"size": ["large", "small", "default"]},
}


def run(q):
    start(q, [("parcel", "Посылка DHL", "progress", PARCEL, "📦")])
    to_page(q, 2)
    placed_before = len(widgets(q))
    card_before = server_card(q, "parcel")
    q.launch()
    state_before = relay_state(q).get("placed", [])

    q.flow_begin("HOME-F15", "Settings › Home Screen Widgets → the card → «На экран «Домой»»")
    q.tap_text(q.L("Settings", "Настройки"), exact=True)
    q.tap(q.L("Home Screen Widgets", "Виджеты на экране «Домой»"), timeout=10)
    q.shot("settings-list")
    q.tap("Посылка DHL", type="Button", timeout=8)
    q.shot("row-action-sheet")
    q.tap_text(q.L("Add to Home Screen", "На экран «Домой»"))
    q.see(id="relay-home-sheet", timeout=8)
    q.step("A tap on the preview and on the sheet's body changes nothing (only «Понятно» and a swipe close it)")
    q.tap(id="relay-home-sheet-preview-m")
    q.tap(id="relay-home-sheet")
    q.see(id="relay-home-sheet-preview-m")
    q.step("Swipe the sheet down")
    q.swipe("down", at=(0.5, 0.3), distance=0.6)
    time.sleep(1.0)
    q.not_see(id="relay-home-sheet", timeout=4)
    q.see("Посылка DHL", timeout=5)

    q.step("The chat button's sheet: «Закрыть»")
    q.back()
    q.tap_text(q.L("Chats", "Чаты"), exact=True)
    open_bot_chat(q)
    tap_newest_add_button(q, "Посылка DHL")
    q.see(id="relay-home-sheet", timeout=8)
    # rc-2 HOME-002: Telegram's glass ✕ (a modal's first screen), which has no label in the tree, as Telegram's own.
    closes = q.find(q.L("Close", "Закрыть"), exact=True, type="Button")
    if closes and closes[0].y < q.screen_h * 0.3:
        q.tap(q.L("Close", "Закрыть"), exact=True, type="Button")
    else:
        sheet = q.find(id="relay-home-sheet")[0]
        q.tap_xy(sheet.x + 37, sheet.y + 39, "the sheet's ✕ (Telegram's glass close)")
    q.not_see(id="relay-home-sheet", timeout=4)

    q.step("Still true: nothing placed, nothing changed")
    q.check(relay_state(q).get("placed", []) == state_before, "Relay's placed widgets unchanged")
    after = server_card(q, "parcel")
    q.check(after.get("data_rev") == card_before.get("data_rev"), "the card unchanged on the server")
    to_page(q, 2)
    q.check(len(widgets(q)) == placed_before, "no widget placed (%d)" % placed_before)
