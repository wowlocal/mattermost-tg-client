"""AC-SET-F7: an unknown setting, a value the setting does not take, a chat that does not exist: an error, nothing on
screen."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, screen, ui  # noqa: E402

META = {
    "id": "agent-control/set-unknown",
    "title": "Unknown setting, bad value, unknown chat",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F7"],
    "tags": ["agent-control", "settings"],
}


def run(q):
    chat_list(q)
    q.tap(q.L("Search", "Поиск"))
    q.back()
    before = screen(q)
    expect(q, ui(q, "ui_settings_set", id="appearance.nope", value=True).get("error") == "unknown_setting", "unknown id accepted")
    bad = ui(q, "ui_settings_set", id="appearance.text_size", value="gigantic")
    expect(q, bad.get("error") == "bad_value" and "regular" in (bad.get("values") or []), "bad value accepted: %s" % bad)
    expect(q, ui(q, "ui_settings_set", id="chat.mute", chat="~no-such-chat", value="1h").get("error") == "not_found", "unknown chat accepted")
    expect(q, screen(q) == before, "the screen changed")
    q.not_see(q.L("Undo", "Отменить"), timeout=2)
