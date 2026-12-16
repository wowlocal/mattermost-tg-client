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
    field = q.see(q.L("Message", "Сообщение"), ocr="only", timeout=8)
    q.flow_begin("AC-SET-F1", "the agent changes a setting while the person is in a chat")
    hold(q)
    out = ui(q, "ui_settings_set", id="notifications.in_app_sounds", value=False)
    expect(q, out.get("toast") is True, "no toast: %s" % out)
    toast = q.see(q.L("Sounds in App", "Звук в приложении"), ocr="only", timeout=6)
    q.shot("toast-in-chat")
    still = q.find(q.L("Message", "Сообщение"), ocr="only")
    hold(q, False)
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(1.0)
    expect(q, bool(still), "the composer's field is hidden while the toast shows")
    expect(q, toast.cy < field.y - 10, "the toast (y=%.0f) is not above the composer (y=%.0f)" % (toast.cy, field.y))
    expect(q, setting(q, "notifications.in_app_sounds") is True, "Undo did not restore the setting")
