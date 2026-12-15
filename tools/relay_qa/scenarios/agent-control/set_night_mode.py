"""AC-SET-F1, AC-SET-F2: the agent turns night mode on; the person sees the toast and Undo puts it back; both persist
across a relaunch."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, hold, setting, ui  # noqa: E402

META = {
    "id": "agent-control/set-night-mode",
    "title": "Night mode on from the agent, toast, Undo, relaunch",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F1", "AC-SET-F2"],
    "tags": ["agent-control", "settings"],
    "surfaces": ["relay-agent-toast"],
}


def run(q):
    hold(q)
    chat_list(q)
    ui(q, "ui_settings_set", id="appearance.auto_night", value="off")
    ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
    q.tap(q.L("Undo", "Отменить")) if q.wait_for(q.L("Undo", "Отменить"), timeout=1.5) else None
    time.sleep(1.0)
    out = ui(q, "ui_settings_set", id="appearance.night_mode", value=True)
    expect(q, out.get("ok") and out.get("toast") is True, "set failed or no toast: %s" % out)
    q.see(q.L("Night Mode → On", "Ночной режим → Вкл"), timeout=6)
    q.shot("night-toast")
    # The person checks Settings ▸ Appearance: the row says on.
    expect(q, setting(q, "appearance.night_mode") is True, "night mode not on after the set")
    q.launch()
    time.sleep(3)
    expect(q, setting(q, "appearance.night_mode") is True, "night mode lost after relaunch")
    # Undo (a new change, then its Undo): the theme goes back.
    out = ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
    expect(q, out.get("ok"), "second set failed: %s" % out)
    q.tap(q.L("Undo", "Отменить"))
    time.sleep(1.5)
    expect(q, setting(q, "appearance.night_mode") is True, "Undo did not restore night mode")
    q.not_see(q.L("Undo", "Отменить"), timeout=2)
    ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
    hold(q, False)
