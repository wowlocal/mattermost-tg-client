"""After a live switch English → Русский, Settings' «Edit» button follows (rc-1 QA, Russian interface, RU-F3).

Found on a2f961a130: Settings ▸ Язык → English → back → Chats → Settings → Language → Русский → back: every Settings row is Russian, but
the navigation bar's button still reads «Edit» (it read «Изм.» before the switches) until the app is relaunched.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _locale_common import open_language, pick, to_settings  # noqa: E402

META = {
    "id": "locale/live-switch-settings-edit",
    "title": "Live English ↔ Русский: Settings' Edit button switches too, both ways",
    "spec": "docs/relay-ru-locale.md",
    "flows": ["RU-F3"],
    "tags": ["locale", "settings"],
    "run_on": {"size": ["default", "small", "large"]},   # reads the tab bar's titles; the iPad's bar has icons only
    "bugs": ["LOCA-001"],
}


def run(q):
    q.flow_begin("RU-F3", "Русский → English → Русский, live, then Settings' bar")
    q.see("Чаты", exact=True, ocr="only", timeout=15)
    to_settings(q)
    open_language(q)
    pick(q, "English", "Language")
    q.back()
    q.see("Settings", exact=True, ocr="only", timeout=6)
    q.step("Use the app in English for a moment: Chats, then back to Settings")
    q.tap_text("Chats", exact=True)
    q.see("Chats", exact=True, ocr="only", timeout=6)
    to_settings(q)
    open_language(q)
    pick(q, "Русский", "Язык")
    q.back()
    q.see("Настройки", exact=True, ocr="only", timeout=6)
    q.shot("settings-after-live-switch")
    q.see("Изм.", exact=True, ocr="only", timeout=4)
    q.not_see("Edit", exact=True, ocr="only", timeout=2)
    q.step("Русский → English (LOCA-001: «Изм.» stayed until a relaunch)")
    open_language(q)
    pick(q, "English", "Language")
    q.back()
    q.see("Settings", exact=True, ocr="only", timeout=6)
    q.shot("settings-after-switch-to-english")
    q.see("Edit", exact=True, ocr="only", timeout=4)
    q.not_see("Изм.", exact=True, ocr="only", timeout=1)
    q.step("Back to Русский (the lane's language)")
    open_language(q)
    pick(q, "Русский", "Язык")
    q.back()
    q.see("Настройки", exact=True, ocr="only", timeout=6)
