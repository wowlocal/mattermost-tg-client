"""Android, AC-NAV: the agent takes the person to a Settings page; with the agent's sheet up, the sheet steps aside into
Telegram's minimized bar first (rc-2) and the page opens under it; the bar brings the conversation back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_ac import BOT, chat_list, expect, screen, ui  # noqa: E402

META = {
    "id": "android/agent-control-navigate",
    "title": "Android: the agent opens a Settings page; the sheet minimizes for it",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F2"],
    "tags": ["android", "agent-control"],
    "platforms": ["android"],
}

BAR_OPEN = ("Open, " + BOT, "Открыть, " + BOT)


def run(q):
    chat_list(q)
    q.tap(("Ask " + BOT, "Спросить: " + BOT))
    time.sleep(2.0)
    expect(q, screen(q).get("kind") == "agent_sheet", "the sheet did not open")
    q.flow_begin("AC-NAV-F2", "the agent opens Settings › Appearance from the sheet's conversation")
    out = ui(q, "ui_navigate", route={"to": "settings", "page": "appearance"})
    expect(q, out.get("ok"), "navigate failed: %s" % out)
    time.sleep(1.5)
    s = screen(q)
    expect(q, s.get("kind") == "settings" and s.get("page") == "appearance", "not on Appearance: %s" % s)
    q.see(("Night Mode", "Ночной режим", "Color theme", "Цветовая тема"), timeout=5, ocr="only")
    q.see(BAR_OPEN, timeout=4)
    q.shot("appearance-with-bar")
    q.tap(BAR_OPEN)
    time.sleep(2.0)
    expect(q, screen(q).get("kind") == "agent_sheet", "the bar did not bring the conversation back")
    q.key("back")
    time.sleep(1.0)
    chat_list(q)
