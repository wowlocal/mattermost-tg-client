"""Regression AGEN-001: in a chat, the agent's change toast sits above the composer (Telegram's toasts sit above the
input panel), never over the message field."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import close_bar_if_any, expect, hold, setting, to_root, ui  # noqa: E402
from _ac_common import open_chat  # noqa: E402

META = {
    "id": "agent-control/toast-above-composer",
    "title": "In a chat, the change toast sits above the composer",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F1"],
    "tags": ["agent-control", "settings", "regression"],
    "bugs": ["AGEN-001"],
    "surfaces": ["relay-agent-toast"],
}


def run(q):
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    ui(q, "ui_settings_set", id="notifications.in_app_sounds", value=True)
    time.sleep(6.5)
    open_chat(q, "Off-Topic")
    # The composer's text field (its placeholder «Сообщение», or a draft a shared lane left in it): what it shows must
    # stay readable while the toast is up.
    field = q.see(type="TextArea", timeout=8)

    def field_text():
        return [t for t in q.d.texts() if field.x - 6 <= t.cx <= field.x + field.w + 6
                and field.y - 8 <= t.cy <= field.y + field.h + 8]
    before = field_text()
    expect(q, bool(before), "the composer's field shows no text (placeholder or draft) before the toast")
    q.flow_begin("AC-SET-F1", "the agent changes a setting while the person is in a chat")
    hold(q)
    out = ui(q, "ui_settings_set", id="notifications.in_app_sounds", value=False)
    expect(q, out.get("toast") is True, "no toast: %s" % out)
    # The setting's own title, as the app names it («In-App Sounds» / «Звук в приложении»).
    toast = q.see(out.get("title") or q.L("In-App Sounds", "Звук в приложении"), ocr="only", timeout=6)
    q.shot("toast-in-chat")
    still = field_text()
    hold(q, False)
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(1.0)
    expect(q, bool(still), "the composer's field is hidden while the toast shows")
    expect(q, toast.cy < field.y - 10, "the toast (y=%.0f) is not above the composer (y=%.0f)" % (toast.cy, field.y))
    expect(q, setting(q, "notifications.in_app_sounds") is True, "Undo did not restore the setting")
