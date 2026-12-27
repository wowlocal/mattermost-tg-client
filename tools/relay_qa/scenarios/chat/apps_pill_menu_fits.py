"""The composer's Apps pill menu fits its Russian words (rc-1 QA, Russian interface; seam chat ↔ Apps).

Found on a2f961a130 (Russian): in the bot's DM, «Приложения» → the menu lists the bot's apps with «НОВОЕ» badges and
«обновлено 24 м…»: the update time is cut («обновлено 24 мин назад» does not fit) and the second row's «НОВОЕ» badge
is clipped by the menu's right edge.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import open_bot_dm  # noqa: E402

META = {
    "id": "chat/apps-pill-menu-fits",
    "title": "Apps pill menu: update times and badges are whole",
    "spec": "docs/relay-nav-activity-hub.md",
    "flows": ["CHAT-COMPOSER-2", "RU-F7"],
    "tags": ["chat", "regression"],
    "bugs": ["CHAT-025"],
    # An app of the dev bot for the person (the pill shows only with apps, §4.2); a fresh version makes them «new»
    "seed": [{"op": "app_push", "slug": "qa-composer-app", "name": "QA Notes",
              "files": {"index.html": "<!doctype html><title>QA Notes</title><h1>QA Notes</h1>"}},
             # A second app: with one the pill opens it at once and its menu never shows (rc-fix's person had one).
             {"op": "app_push", "slug": "qa-order-tracker", "name": "Order Tracker",
              "files": {"index.html": "<!doctype html><title>Order Tracker</title><h1>Order Tracker</h1>"}},
             {"op": "wait", "seconds": 2.0}],
}

CUT = re.compile(r"(обновлено|updated).*(…|\.\.\.)\s*$")


def run(q):
    q.flow_begin("CHAT-COMPOSER-2", "tap the Apps pill in the bot's DM")
    open_bot_dm(q)
    q.tap(id="relay-composer-apps")
    q.see(("All Apps", "Все приложения"), ocr="only", timeout=6)
    q.shot("apps-pill-menu")
    cut = [t.label for t in q.d.texts() if CUT.search(t.label)]
    q.check(not cut, "the apps' update times are whole, not cut: %r" % cut[:2])
    # Both seeded apps are new: each row's badge is read whole («НОВОЕ» / "NEW"); a badge run past the menu's edge
    # reads as a stub («НОВО», «HOBO») or not at all (the bug on a2f961a130: Order Tracker's badge).
    word = q.L("NEW", "НОВОЕ")
    whole = [t for t in q.d.texts() if t.label.strip().upper().replace("H", "Н").replace("O", "О").replace("B", "В").replace("E", "Е") == word.replace("H", "Н").replace("O", "О").replace("B", "В").replace("E", "Е")]
    q.check(len(whole) >= 2, "both apps' «%s» badges are whole: %d of 2 (%r)" % (word, len(whole), [t.label for t in q.d.texts() if t.label.strip()[:2].upper() in ("НО", "HO", "NE")]))
    q.key("escape")
