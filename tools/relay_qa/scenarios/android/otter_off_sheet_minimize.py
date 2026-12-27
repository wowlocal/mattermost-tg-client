"""Android, OTTER-F14 (sheet minimize with the otter off): with «Плавающая выдра» off, the agent's sheet minimizes into
Telegram's minimized bar exactly as in rc-2 (agent-control/sheet-minimize with the otter off); the bar's tab brings it
back; the back arrow closes it. The otter is turned back on at the end."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_ac import BOT, open_sheet_from_otter  # noqa: E402
from _android_otter import OTTER, chat_list, expect, otter, screen, setting, ui  # noqa: E402

META = {
    "id": "android/otter-off-sheet-minimize",
    "title": "Android: with the otter off, the sheet minimizes into Telegram's bar as in rc-2",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F14"],
    "tags": ["android", "otter", "agent-control"],
    "platforms": ["android"],
}

ASK = ("Ask " + BOT, "Спросить " + BOT)
MINIMIZE = ("Minimize", "Свернуть")
BAR_OPEN = ("Open, " + BOT, "Открыть, " + BOT)


def opened(q):
    for _ in range(6):
        if screen(q).get("kind") == "agent_sheet":
            return True
        time.sleep(0.8)
    return False


def run(q):
    chat_list(q)
    ui(q, "ui_settings_set", id="relay.otter", value=False)
    time.sleep(6.0)  # the change bulletin goes
    expect(q, setting(q, "relay.otter") is False, "the otter is still on")
    q.not_see(id=OTTER, timeout=2)
    q.flow_begin("OTTER-F14", "the sheet minimizes into Telegram's bar")
    open_sheet_from_otter(q)   # rc-4: the otter is the only agent entry
    expect(q, opened(q), "the agent's sheet did not open")
    q.tap(MINIMIZE)
    time.sleep(1.5)
    expect(q, screen(q).get("kind") == "chats", "the chat list is not on top after Minimize")
    q.see(BAR_OPEN, timeout=4)
    q.expect_count(BAR_OPEN, 1)
    q.not_see(id=OTTER, timeout=1)
    q.shot("minimized-bar-otter-off")
    q.tap(BAR_OPEN)
    expect(q, opened(q), "the bar did not bring the sheet back")
    q.tap(("Go back", "Назад"), exact=True)
    time.sleep(1.5)
    q.not_see(BAR_OPEN, timeout=2)
    q.step("The otter on again")
    ui(q, "ui_settings_set", id="relay.otter", value=True)
    time.sleep(1.5)
    expect(q, otter(q, timeout=6) is not None, "no otter after turning it back on")
