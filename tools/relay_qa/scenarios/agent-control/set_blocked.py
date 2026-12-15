"""AC-SET-F4: with auto-night «Как в системе» and the simulator in dark appearance, the agent's night mode off is
refused as `blocked_by: appearance.auto_night`: nothing changes on screen, no toast, and the Night Mode row is
disabled in Settings too."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import close_bar_if_any, expect, hold, screen, setting, settings_page, to_root, ui  # noqa: E402

META = {
    "id": "agent-control/set-blocked",
    "title": "Night mode under auto-night: blocked, nothing changes, the row is disabled",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F4"],
    "tags": ["agent-control", "settings", "regression"],
    "bugs": ["AGEN-010"],
    "surfaces": ["relay-agent-toast"],
}


def run(q):
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    q.log("SETUP simulator appearance dark (the system's dark mode, what auto-night follows)")
    q.d.op("appearance", mode="dark")
    try:
        ui(q, "ui_settings_set", id="appearance.auto_night", value="system")
        time.sleep(6.5)  # the setup's own toast goes (not held)
        hold(q)
        q.shot("dark-by-system")
        q.flow_begin("AC-SET-F4", "the agent asks for day while the system is dark")
        before = setting(q, "appearance.night_mode")
        out = ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
        expect(q, not out.get("toast"), "a toast for a refused change: %s" % out)
        q.not_see(q.L("Night Mode", "Ночной режим"), ocr="only", timeout=3)  # no toast on the chat list
        expect(q, setting(q, "appearance.night_mode") == before, "the value changed although blocked")
        q.shot("nothing-changed")
        # The person looks at Settings ▸ Оформление: the Night Mode row is disabled there too.
        settings_page(q, "Appearance", "Оформление")
        rows = q.wait_for(q.L("Night Mode", "Ночной режим"), exact=True, timeout=5)
        expect(q, bool(rows), "no Night Mode row on Appearance")
        q.shot("row-disabled")
        # A disabled Telegram switch row ignores a tap: the value stays.
        switches = [e for e in q.find(type="CheckBox") if abs(e.cy - rows[0].cy) < 20]
        if switches:
            q.tap_xy(switches[0].cx, switches[0].cy, "the Night Mode switch (unlabelled CheckBox in the row)")
        else:
            q.tap(q.L("Night Mode", "Ночной режим"), exact=True)
        time.sleep(1.0)
        expect(q, setting(q, "appearance.night_mode") == before, "the Night Mode row is not disabled under auto-night")
        # The agent's answer: the screen is dark and stays dark, so «done» would be a lie. The spec: blocked_by.
        expect(q, not out.get("ok") and out.get("blocked_by") == "appearance.auto_night",
               "night mode off under system auto-night (screen dark) answered %s, not blocked_by "
               "appearance.auto_night" % {k: out.get(k) for k in ("ok", "outcome", "unchanged", "blocked_by")})
    finally:
        ui(q, "ui_settings_set", id="appearance.auto_night", value="off")
        q.log("SETUP simulator appearance light")
        q.d.op("appearance", mode="light")
        hold(q, False)
