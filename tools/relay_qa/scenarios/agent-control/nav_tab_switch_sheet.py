"""Regression (AC-ANY-F5 «a navigation minimizes it», AC-NAV-F10 «Вернуться» after a tab switch): from the agent's
sheet over Settings, `to: chats` switches to the Chats tab; the sheet must go into Telegram's minimized bar (not
vanish) and «Вернуться» must bring Settings and the sheet back. Found 2026-12-15 on 8c72977c07: the sheet is closed
outright and no «Вернуться» shows."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (bar_title, close_bar_if_any, close_sheet, expect, hold, open_sheet, screen,  # noqa: E402
                        to_root, ui)

META = {
    "id": "agent-control/nav-tab-switch-sheet",
    "title": "A tab-switching jump from the sheet keeps the sheet (bar) and offers «Вернуться»",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F10", "AC-ANY-F5"],
    "tags": ["agent-control", "navigation", "sheet", "regression", "ipad"],
    "bugs": ["AGEN-012"],
    "surfaces": ["relay-agent-sheet", "relay-agent-back-toast"],
}


def run(q):
    hold(q)
    to_root(q, "chats")
    close_bar_if_any(q)
    to_root(q, "settings")
    open_sheet(q)
    q.step("The agent takes the person to the chat list (a tab switch)")
    out = ui(q, "ui_navigate", route={"to": "chats"})
    expect(q, out.get("ok") and out.get("outcome") == "opened", "navigate did not open: %s" % out)
    time.sleep(1.8)
    expect(q, screen(q).get("kind") == "chats", "not on the chat list")
    q.shot("after-tab-switch")
    bar = bool(bar_title(q))
    back = bool(q.find(q.L("Back", "Вернуться"), ocr="only"))
    q.log("minimized bar: %s, «Вернуться»: %s" % (bar, back))
    if back:
        q.tap_text(q.L("Back", "Вернуться"))
        time.sleep(2.0)
        q.see(id="relay-agent-sheet", timeout=4)
        close_sheet(q)
    hold(q, False)
    expect(q, bar or back, "the sheet vanished: no minimized bar and no «Вернуться» after a tab-switching jump")
    expect(q, back, "no «Вернуться» after a jump that switched tabs")
