"""AC-ANY-F5: from the agent's sheet the person asks «открой настройки уведомлений» → the agent's navigation minimizes
the sheet into Telegram's bar and pushes Settings ▸ Уведомления; the bar brings the conversation back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (bar_title, close_bar_if_any, close_sheet, expect, hold, mine_since, now_ms,  # noqa: E402
                        open_sheet, restore_from_bar, screen, send_text, to_root, ui)

META = {
    "id": "agent-control/sheet-navigate",
    "title": "Navigate from the sheet: it minimizes, the page is pushed",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-ANY-F5"],
    "tags": ["agent-control", "sheet", "navigation", "smoke"],
    "surfaces": ["relay-agent-sheet"],
    "run_on": {"size": ["default", "small", "large"]},   # Telegram's minimized bar is the phone's: in the iPad's split layout the sheet goes into the agent button (AGEN-017)
}

ASK = "открой настройки уведомлений"


def run(q):
    hold(q)
    to_root(q, "chats")
    close_bar_if_any(q)
    # With the floating otter on, the sheet goes into the otter, not into Telegram's bar (OTTER-F14). This used to pass
    # only after a scenario that had left the otter off.
    q.setup("otter", do="enable", on="0")
    open_sheet(q)
    t0 = now_ms()
    send_text(q, ASK)
    asked = [p for p in mine_since(q, t0 - 3000) if ASK in (p.get("message") or "")]
    expect(q, bool(asked), "the request did not reach the server")
    q.flow_begin("AC-ANY-F5", "the agent answers with a navigation while the sheet is up")
    out = ui(q, "ui_navigate", route={"to": "settings", "page": "notifications"}, origin_post=asked[0]["id"])
    expect(q, out.get("ok") and out.get("outcome") == "opened", "navigate from the sheet did not open: %s" % out)
    time.sleep(1.8)
    q.not_see(id="relay-agent-sheet", timeout=2)
    q.see(q.L("Notifications", "Уведомления"), timeout=4)
    expect(q, bool(bar_title(q)), "the sheet is not minimized into Telegram's bar")
    now = screen(q)
    expect(q, now.get("kind") == "settings", "Settings ▸ Уведомления is not on top: %s" % now)
    q.shot("navigated-from-sheet")
    hold(q, False)  # the sheet's context toast covers the newest messages while held
    restore_from_bar(q)
    time.sleep(6.0)
    q.see(ASK, ocr="only", timeout=5)
    q.shot("sheet-back")
    close_sheet(q)
    q.back()
