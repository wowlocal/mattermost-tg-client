"""AC-SET-F8: the list query finds night mode by Russian words, titled in the app's language."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, ui  # noqa: E402

META = {"id": "agent-control/list-ru-en", "title": "relay_settings_list query in RU, titles in the app language",
        "spec": "docs/relay-agent-control.md", "flows": ["AC-SET-F8"], "tags": ["agent-control", "settings"]}


def run(q):
    chat_list(q)
    q.tap(q.L("Search", "Поиск"))
    q.back()
    out = ui(q, "ui_settings_list", query="тёмная")
    night = [s for s in out.get("settings", []) if s.get("id") == "appearance.night_mode"]
    expect(q, night, "night mode not found by «тёмная»")
    expect(q, night[0].get("title") == q.L("Night Mode", "Ночной режим"), "title not in the app language: %s" % night[0].get("title"))
