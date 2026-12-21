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
    "bugs": ["AGEN-020"],
    "tags": ["android", "agent-control", "regression"],
    "platforms": ["android"],
}

BAR_OPEN = ("Open, " + BOT, "Открыть, " + BOT)
OTTER = "relay-otter"


def run(q):
    # Both paths: with the floating otter on (rc-3's default) the sheet steps aside into the otter, with it off into
    # Telegram's bar (rc-3: with the otter on the page never opened, the sheet's stack took it and closed with it).
    try:
        for otter_on in (True, False):
            ui(q, "ui_settings_set", id="relay.otter", value=otter_on)
            time.sleep(1.0)
            one(q, otter_on)
    finally:
        ui(q, "ui_settings_set", id="relay.otter", value=True)


def one(q, otter_on):
    chat_list(q)
    # rc-4: one agent entry at a time: the round agent button only while the otter is off, else the otter opens it.
    if q.find(("Ask " + BOT, "Спросить " + BOT)):
        q.tap(("Ask " + BOT, "Спросить " + BOT))
    else:
        q.tap(id="relay-otter")
    time.sleep(2.0)
    expect(q, screen(q).get("kind") == "agent_sheet", "the sheet did not open")
    q.flow_begin("AC-NAV-F2", "the agent opens Settings › Appearance from the sheet's conversation (otter %s)" % ("on" if otter_on else "off"))
    out = ui(q, "ui_navigate", route={"to": "settings", "page": "appearance"})
    expect(q, out.get("ok"), "navigate failed: %s" % out)
    time.sleep(1.5)
    s = screen(q)
    expect(q, s.get("kind") == "settings" and s.get("page") == "appearance", "not on Appearance: %s" % s)
    q.see(("Night Mode", "Ночной режим", "Color theme", "Цветовая тема"), timeout=5, ocr="only")
    if otter_on:
        q.not_see(BAR_OPEN, timeout=2)
        q.see(id=OTTER, timeout=4)
        q.shot("appearance-with-otter")
        q.tap(id=OTTER)
    else:
        q.see(BAR_OPEN, timeout=4)
        q.shot("appearance-with-bar")
        q.tap(BAR_OPEN)
    time.sleep(2.0)
    expect(q, screen(q).get("kind") == "agent_sheet", "the bar did not bring the conversation back")
    q.key("back")
    time.sleep(1.0)
    chat_list(q)
