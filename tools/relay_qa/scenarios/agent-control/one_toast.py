"""AC-SET-F11: two changes within 2 s (night mode, text size) → one toast «… · изменено настроек: 2 · Отменить» → Undo
reverts both, and no second toast."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import close_bar_if_any, expect, hold, setting, to_root, ui  # noqa: E402

META = {
    "start_at_chats": True,
    "id": "agent-control/one-toast",
    "title": "Two changes in one turn: one toast, Undo reverts both",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F11"],
    "tags": ["agent-control", "settings", "smoke"],
    "surfaces": ["relay-agent-toast"],
}


def run(q):
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    ui(q, "ui_settings_set", id="appearance.auto_night", value="off")
    ui(q, "ui_settings_set", id="appearance.night_mode", value=False)
    ui(q, "ui_settings_set", id="appearance.text_size", value="regular")
    time.sleep(6.5)
    hold(q)
    q.flow_begin("AC-SET-F11", "night mode and text size within 2 s")
    t0 = time.time()
    a = ui(q, "ui_settings_set", id="appearance.night_mode", value=True)
    b = ui(q, "ui_settings_set", id="appearance.text_size", value="large")
    q.log("two sets in %.1f s" % (time.time() - t0))
    expect(q, a.get("ok") and b.get("ok"), "a set failed: %s / %s" % (a, b))
    q.see(q.L("settings", "настроек: 2"), timeout=6)  # «… · изменено настроек: 2» wraps: OCR reads its lines apart
    q.see(q.L("changed 2", "изменено"), timeout=2)
    q.expect_count(q.L("Undo", "Отменить"), n=1, ocr="only", timeout=3)
    q.shot("one-toast")
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(2.0)
    q.not_see(q.L("Undo", "Отменить"), timeout=3)
    q.shot("after-undo")
    expect(q, setting(q, "appearance.night_mode") is False, "Undo did not turn night mode back off")
    expect(q, setting(q, "appearance.text_size") == "regular", "Undo did not put the text size back")
    hold(q, False)
    ui(q, "ui_settings_set", id="appearance.text_size", value="system")
