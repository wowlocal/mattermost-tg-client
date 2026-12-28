"""A long press on a tab's card opens Telegram's context menu with the card lifted, not UIKit's menu
(pipeline BROW-012; the Hub's H1 did the same for its cards).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/card-menu-is-telegram",
    "title": "A start page tile's long press is Telegram's context menu",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["browser", "regression", "parity", "ipad"],
    "bugs": ["BROW-012"],
    "surfaces": ["relay-start-"],
}


def run(q):
    open_browser(q)
    tiles = q.find(id="relay-start-favorite-dns-shop.ru") or [e for e in q.screen() if e.id.startswith("relay-start-favorite-") and "remove" not in e.id]
    if not tiles:
        q.step("No favourite on this account: a recent site's row instead")
        tiles = [e for e in q.screen() if e.id.startswith("relay-start-recent-")]
    q.check(bool(tiles), "a tile or a recent site to hold")
    if not tiles:
        return
    q.long_press(None, id=tiles[0].id, hold=1.0)
    # Telegram's rows (its menu, not UIKit's): «Убрать из избранного» / «В избранное».
    q.see(("Remove from Favorites", "Убрать из избранного", "Add to Favorites", "В избранное"), ocr="only", timeout=4)
    # Telegram's ContextController lays its VoiceOver dismiss area over the screen (VoiceOver.DismissContextMenu);
    # UIKit's menu has none (it was absent on the bad build).
    q.see(("Dismiss Context Menu", "Закрыть контекстное меню"), ocr=False, timeout=3)
    q.shot("tile-menu")
    q.tap_xy(q.screen_w * 0.5, q.screen_h * 0.06, "the dimmed area above the menu")
    q.not_see(("Remove from Favorites", "Убрать из избранного"), ocr="only", timeout=3)
