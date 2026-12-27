"""Android, AC-SET-F1/F2: the agent turns night mode on; the device sets it the way the Settings row does, shows
Telegram's bulletin with Undo, and Undo puts it back. First Android emulator run of agent control (rc-2)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_ac import chat_list, expect, setting, ui  # noqa: E402

META = {
    "id": "android/agent-control-settings",
    "title": "Android: night mode from the agent, bulletin, Undo",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F1", "AC-SET-F2"],
    "tags": ["android", "agent-control"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    ui(q, "ui_settings_set", id="appearance.auto_night", value="off")
    ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
    time.sleep(2.0)
    q.flow_begin("AC-SET-F1", "the agent sets night mode")
    out = ui(q, "ui_settings_set", id="appearance.night_mode", value=True)
    expect(q, out.get("ok") and out.get("toast") is True, "set failed or no toast: %s" % out)
    undo = q.wait_for(("Undo", "Отменить", "ОТМЕНИТЬ", "UNDO"), timeout=4, ocr="only")
    q.shot("night-bulletin")
    expect(q, setting(q, "appearance.night_mode") is True, "night mode not on after the set")
    # One bulletin per turn: a second change while it shows joins it («changed 2 settings») and its Undo reverts both.
    # Let the first one go (5 s) so this Undo is about the second change only.
    q.not_see(("Undo", "Отменить", "ОТМЕНИТЬ", "UNDO"), timeout=8, ocr="only")
    q.flow_begin("AC-SET-F2", "Undo on the bulletin")
    out = ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
    expect(q, out.get("ok"), "second set failed: %s" % out)
    q.tap(("Undo", "Отменить", "ОТМЕНИТЬ", "UNDO"), ocr="only", timeout=4)
    time.sleep(2.0)
    expect(q, setting(q, "appearance.night_mode") is True, "Undo did not restore night mode")
    expect(q, bool(undo), "the first change showed no Undo")
    ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
