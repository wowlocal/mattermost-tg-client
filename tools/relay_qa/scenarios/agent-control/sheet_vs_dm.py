"""AC-ANY-F6: with the agent's sheet minimized, the person opens the agent's DM from the chat list → the sheet closes
(one live controller per topic), the bar is gone, and the DM shows what was written in the sheet."""
import os
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (BOT, bar_title, close_bar_if_any, expect, minimize_sheet, open_sheet, screen,  # noqa: E402
                        send_text, to_root)

META = {
    "id": "agent-control/sheet-vs-dm",
    "title": "Opening the full DM closes the minimized sheet",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-ANY-F6"],
    "tags": ["agent-control", "sheet", "regression"],
    "bugs": ["AGEN-013"],
    "surfaces": ["relay-agent-sheet", "relay-agent-entry-tabbar"],
    "run_on": {"size": ["default", "small", "large"]},   # Telegram's minimized bar is the phone's: in the iPad's split layout the sheet goes into the agent button (AGEN-017)
}


def run(q):
    note = "Заметка из окна %s" % str(uuid.uuid4().int % 9000 + 1000)
    to_root(q, "chats")
    close_bar_if_any(q)
    open_sheet(q)
    send_text(q, note)
    time.sleep(5.0)  # the sheet's context toast covers the newest message for its first seconds
    q.see(note, ocr="only", timeout=5)
    minimize_sheet(q)
    expect(q, bool(bar_title(q)), "the sheet did not minimize into the bar")
    q.shot("minimized")
    q.flow_begin("AC-ANY-F6", "the person opens the agent's DM from the chat list")
    q.tap(BOT)
    time.sleep(2.0)
    dm = screen(q)
    expect(q, dm.get("kind") in ("chat", "thread"), "the DM did not open: %s" % dm)
    q.shot("dm-open")
    bar_left = bool(bar_title(q))
    note_in_dm = bool(q.wait_for(note, ocr="only", timeout=6))
    expect(q, not bar_left, "the minimized sheet stays open (its bar is still there) with the full DM open")
    expect(q, note_in_dm, "the DM does not show what was written in the sheet (%r)" % note)
    q.back()
    time.sleep(1.2)
    q.shot("back-on-chats")
    expect(q, not bar_title(q), "the minimized bar came back after leaving the DM")
