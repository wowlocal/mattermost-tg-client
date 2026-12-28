"""AC-SET-F3: the person taps the change toast's text: Settings ▸ Оформление opens with the Night Mode row in view,
and Back returns to the chat list."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import close_bar_if_any, expect, hold, screen, setting, to_root, ui  # noqa: E402

META = {
    "start_at_chats": True,
    "id": "agent-control/toast-opens-row",
    "title": "Tap on the change toast opens the setting's row; Back returns",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F3"],
    "tags": ["agent-control", "settings", "smoke", "ipad"],
    "surfaces": ["relay-agent-toast"],
}


def run(q):
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    ui(q, "ui_settings_set", id="appearance.auto_night", value="off")
    ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
    time.sleep(6.5)  # the baseline's own toast goes (not held)
    hold(q)
    q.flow_begin("AC-SET-F3", "the agent turns night mode on; the person taps the toast's text")
    out = ui(q, "ui_settings_set", id="appearance.night_mode", value=True)
    expect(q, out.get("ok") and out.get("toast") is True, "set failed or no toast: %s" % out)
    # «Ночной режим → Вкл» wraps after the arrow in the iPad's narrow left column: its first line is enough.
    toast = q.see(q.L("Night Mode", "Ночной режим"), timeout=6)
    q.shot("toast")
    q.tap_text(q.L("Night Mode", "Ночной режим"))
    time.sleep(1.5)
    # Settings ▸ Оформление, the Night Mode row on screen (between the header and the bottom).
    q.see(q.L("Appearance", "Оформление"), timeout=5)
    row = q.wait_for(q.L("Night Mode", "Ночной режим"), exact=True, timeout=5)
    expect(q, bool(row) and 90 < row[0].cy < q.screen_h - 40, "the Night Mode row is not in view: %r" % row)
    now = screen(q)
    expect(q, now.get("kind") == "settings" and now.get("page") == "appearance", "not on Appearance: %s" % now)
    q.not_see(q.L("Night Mode →", "Ночной режим →"), timeout=2)  # the toast went with the tap (the row has no arrow)
    q.shot("row-opened")
    close = [e for e in q.screen() if q.screen_w > 700 and e.w == 44 and e.h == 44 and e.y < 100 and q.screen_w * 0.38 < e.x < q.screen_w * 0.6]
    if close:
        # iPad: the page opens as the detail column's own screen with Telegram's ✕ (no ‹ to go back; unlabelled).
        q.tap_xy(close[0].cx, close[0].cy, "✕ of the detail column's Оформление (iPad)")
    else:
        q.back()
    time.sleep(1.2)
    expect(q, screen(q).get("kind") == "chats", "Back did not return to the chat list")
    q.shot("back-to-chats")
    expect(q, setting(q, "appearance.night_mode") is True, "opening the row changed the setting")
    hold(q, False)
    ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
