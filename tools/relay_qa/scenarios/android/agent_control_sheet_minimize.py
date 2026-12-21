"""Android, AC-ANY-F1/F3: the agent's sheet opens from the round button left of the tab bar; its collapse button and the
system Back minimize it into Telegram-Android's minimized bar (BottomSheetTabs, as mini apps); a tap on the bar brings
it back (and the bar goes); the chat's back arrow closes it (no bar left). rc-2: before, Android had no minimized state
(the sheet only closed)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_ac import BOT, chat_list, expect, open_sheet_from_otter, screen, ui  # noqa: E402

META = {
    "id": "android/agent-control-sheet-minimize",
    "title": "Android: the agent's sheet minimizes into Telegram's bar, comes back, closes",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-ANY-F1", "AC-ANY-F3", "OTTER-F14"],
    "tags": ["android", "agent-control"],
    "platforms": ["android"],
}

ASK = ("Ask " + BOT, "Спросить " + BOT)
MINIMIZE = ("Minimize", "Свернуть")
BAR_OPEN = ("Open, " + BOT, "Открыть, " + BOT)
BACK_ARROW = ("Go back", "Назад")


def opened(q):
    for _ in range(6):
        if screen(q).get("kind") == "agent_sheet":
            return True
        time.sleep(0.8)
    return False


def run(q):
    # Telegram's bar is the otter-off path (OTTER-F14); with the floating otter on (rc-3's default) the sheet goes into
    # the otter instead (android/otter-sheet-collapse). As iOS's agent-control/sheet-minimize.
    ui(q, "ui_settings_set", id="relay.otter", value=False)
    try:
        _run(q)
    finally:
        ui(q, "ui_settings_set", id="relay.otter", value=True)


def _run(q):
    chat_list(q)
    q.flow_begin("AC-ANY-F1", "the otter opens the agent over the chat list (rc-4: the only agent entry)")
    open_sheet_from_otter(q)
    expect(q, opened(q), "the agent's sheet did not open")
    q.see(MINIMIZE, timeout=4)
    q.shot("sheet-open")
    q.flow_begin("AC-ANY-F3", "minimize into Telegram's bar, back from it, close")
    q.tap(MINIMIZE)
    time.sleep(1.5)
    expect(q, screen(q).get("kind") == "chats", "the chat list is not on top after Minimize")
    q.see(BAR_OPEN, timeout=4)
    q.expect_count(BAR_OPEN, 1)
    q.shot("minimized-bar")
    q.tap(BAR_OPEN)
    expect(q, opened(q), "a tap on the bar did not bring the sheet back")
    q.not_see(BAR_OPEN, timeout=2)
    q.step("System Back at the sheet's root minimizes, as a mini app does")
    q.key("back")
    time.sleep(1.5)
    q.see(BAR_OPEN, timeout=4)
    expect(q, screen(q).get("kind") == "chats", "Back did not minimize the sheet")
    q.step("The chat's back arrow closes it: no bar left")
    q.tap(BAR_OPEN)
    expect(q, opened(q), "the bar did not bring the sheet back the second time")
    q.tap(BACK_ARROW, exact=True)
    time.sleep(1.5)
    q.not_see(BAR_OPEN, timeout=2)
    expect(q, screen(q).get("kind") == "chats", "the back arrow did not close the sheet")
    q.shot("closed")
