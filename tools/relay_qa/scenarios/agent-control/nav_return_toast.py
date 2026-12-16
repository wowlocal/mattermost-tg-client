"""AC-NAV-F10: from the agent's sheet over Settings, `to: chat, channel: ~town-square` (a tab switch) → Town Square on
the Chats tab and the toast «…: Town Square · Вернуться» → tap → Settings and the sheet's conversation back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (close_bar_if_any, close_sheet, expect, hold, open_sheet, screen, to_root,  # noqa: E402
                        ui)

META = {
    "id": "agent-control/nav-return-toast",
    "title": "A jump that switched tabs: «Вернуться» brings Settings and the sheet back",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F10"],
    "tags": ["agent-control", "navigation", "sheet"],
    "surfaces": ["relay-agent-back-toast", "relay-agent-sheet"],
}


def run(q):
    town = q.seed("channel_id", team="engineering", channel_name="town-square")["id"]
    hold(q)
    to_root(q, "chats")
    close_bar_if_any(q)
    to_root(q, "settings")
    open_sheet(q)
    under = screen(q)
    q.log("sheet over: %s" % under)
    q.shot("sheet-over-settings")
    q.flow_begin("AC-NAV-F10", "the agent opens Town Square from the sheet over Settings")
    out = ui(q, "ui_navigate", route={"to": "chat", "channel": town})
    expect(q, out.get("ok") and out.get("outcome") == "opened", "navigate did not open: %s" % out)
    time.sleep(1.5)
    now = screen(q)
    expect(q, now.get("kind") == "chat" and now.get("title") == "Town Square", "not in Town Square: %s" % now)
    q.see(q.L("Back", "Вернуться"), ocr="only", timeout=5)
    q.see("Town Square", ocr="only", timeout=3)
    # DEBUG builds only: Telegram's chat-list leak check alerts «ChatControllerCount 2» a second after the list appears
    # with two chats alive (iPad: the detail column's chat and the agent's sheet), and a tap outside the alert only
    # closes it. Close it first, as a person on this build would.
    alert = q.find("ChatControllerCount", ocr="only")
    if alert:
        q.tap_text("OK", exact=True)
        time.sleep(0.8)
    q.see(q.L("Back", "Вернуться"), ocr="only", timeout=3)
    q.shot("return-toast")
    q.tap_text(q.L("Back", "Вернуться"))
    time.sleep(2.0)
    back = ui(q, "ui_screen")
    q.log("after Вернуться: %s" % back)
    sheet = q.find(id="relay-agent-sheet")
    q.shot("returned")
    expect(q, bool(sheet), "the sheet's conversation is not back after «Вернуться»")
    expect(q, (back.get("under") or {}).get("kind") == "settings" or back.get("tab") == "settings",
           "Settings is not under the sheet after «Вернуться»: %s" % back)
    close_sheet(q)
    hold(q, False)
