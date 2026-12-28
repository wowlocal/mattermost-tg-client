"""Regression AGEN-002: with the agent minimized into Telegram's bar, the change toast must stack above the tab bar and
the bar (Telegram reference: «position above the tab bar / input panel / minimized bar»), not cover the tab bar."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (H, bar_title, close_bar_if_any, expect, hold, minimize_sheet, open_sheet, setting,  # noqa: E402
                        to_root, ui)

META = {
    "id": "agent-control/toast-above-bar",
    "title": "The change toast stacks above the tab bar while the agent is minimized",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F1"],
    "tags": ["agent-control", "settings", "regression"],
    "bugs": ["AGEN-002"],
    "surfaces": ["relay-agent-toast"],
    "run_on": {"size": ["default", "small", "large"]},   # Telegram's minimized bar is the phone's: in the iPad's split layout the sheet goes into the agent button (AGEN-017)
}


def run(q):
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    auto = ui(q, "ui_settings_set", id="appearance.auto_night", value="off")
    night = setting(q, "appearance.night_mode")
    if night:
        ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
    if night or auto.get("toast"):
        # Either baseline change can lift the otter. If the toast expires during the tap, the otter moves
        # down and a chat can open underneath the sheet. The toast under test is triggered separately below.
        time.sleep(6.5)
    open_sheet(q)
    minimize_sheet(q)
    expect(q, bool(bar_title(q)), "the sheet did not minimize")
    titles = {q.L("Settings", "Настройки"), q.L("Chats", "Чаты")}
    tabs_before = [t for t in q.d.texts() if t.label in titles
                   and t.cy > H(q) - 200]
    expect(q, {t.label for t in tabs_before} == titles, "the tab bar's titles are not readable before the toast")
    hold(q)
    out = ui(q, "ui_settings_set", id="appearance.night_mode", value=True)
    expect(q, out.get("toast") is True, "no toast: %s" % out)
    toast = q.see(q.L("Night Mode → On", "Ночной режим → Вкл"), timeout=6)
    q.shot("toast-with-bar")
    tabs_after = [t for t in q.d.texts() if t.label in titles
                  and t.cy > H(q) - 200]
    hold(q, False)
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(1.0)
    expect(q, {t.label for t in tabs_after} == titles and toast.cy < min(t.cy for t in tabs_after) - 30,
           "the toast covers the tab bar (tab titles readable: %d, toast at y=%.0f)" % (len(tabs_after), toast.cy))
