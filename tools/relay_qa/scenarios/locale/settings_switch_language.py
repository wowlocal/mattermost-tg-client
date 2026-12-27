"""Settings ▸ Language lists English and Русский and switches live both ways; the choice survives a relaunch
(docs/relay-ru-locale.md RU-F2, RU-F3, RU-F8). Starts on a Russian iPhone with nothing picked (or Русский picked)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _locale_common import open_language, pick, to_settings  # noqa: E402

META = {
    "id": "locale/settings-switch-language",
    "title": "Language: Русский → English → Русский, live and after a relaunch",
    "flows": ["RU-F2", "RU-F3", "RU-F8"],
    "tags": ["locale"],
    "run_on": {"size": ["default", "small", "large"]},   # reads the tab bar's titles; the iPad's bar has icons only
}


def run(q):
    q.flow_begin("RU-F8", "Language opened and left without a tap changes nothing")
    q.see("Чаты", exact=True, ocr="only", timeout=15)
    to_settings(q)
    open_language(q)
    q.shot("language-list-ru")
    q.back()
    q.see("Настройки", exact=True, ocr="only")
    q.not_see("Settings", exact=True, ocr="only")

    q.flow_begin("RU-F2", "Русский → English, live, kept after a relaunch")
    open_language(q)
    pick(q, "English", "Language")
    q.not_see("Язык", exact=True, ocr="only")
    q.shot("language-list-en")
    q.back()
    q.see("Settings", exact=True, ocr="only", timeout=6)
    q.see("Chats", exact=True, ocr="only")
    q.not_see("Настройки", exact=True, ocr="only")
    q.step("Relaunch: English stays although the iPhone is Russian")
    q.launch()
    q.see("Chats", exact=True, ocr="only", timeout=20)
    q.not_see("Чаты", exact=True, ocr="only")
    q.shot("chat-list-en-after-relaunch")

    q.flow_begin("RU-F3", "English → Русский, live, kept after a relaunch")
    to_settings(q)
    open_language(q)
    pick(q, "Русский", "Язык")
    q.back()
    q.see("Настройки", exact=True, ocr="only", timeout=6)
    q.see("Чаты", exact=True, ocr="only")
    q.launch()
    q.see("Чаты", exact=True, ocr="only", timeout=20)
    q.not_see("Chats", exact=True, ocr="only")
    q.shot("chat-list-ru-after-relaunch")
