"""HOME-001: the «На экран «Домой»» button under a bot's home-card announcement follows the app's language when it is
drawn, also on a post stored before the language changed (it was worded once, when the post was stored)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _locale_common import open_language, pick, to_settings  # noqa: E402

META = {
    "id": "locale/home-button-language",
    "title": "Home card button: posted while English, reads «На экран «Домой»» after switching to Русский",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["RU-F3"],
    "tags": ["locale", "home-widgets", "regression"],
    "run_on": {"size": ["default", "small", "large"]},   # reads the tab bar's titles; the iPad's bar has icons only
    "bugs": ["HOME-001"],
}

SLUG = "qa-lang-button"
BOT = "Agent Browser"


def open_bot_dm(q):
    """The bot's DM from the chat list (a real tap on its row), in either language."""
    for _ in range(2):
        q.tap(BOT)
        if q.wait_for(("Voice Message", "Voice message", "Голосовое сообщение"), type="Button", timeout=6):
            return
    q.see(("Voice Message", "Voice message", "Голосовое сообщение"), type="Button", timeout=4)


def back_to_chats(q):
    for _ in range(3):
        if q.find(("Чаты", "Chats"), exact=True, ocr="only"):
            return
        q.back()
        time.sleep(1.0)


def run(q):
    q.step("The app in English (by hand, Settings ▸ Language)")
    to_settings(q)
    open_language(q)
    pick(q, "English", "Language")
    q.back()
    q.see("Settings", exact=True, ocr="only", timeout=8)
    try:
        q.seed("home_remove", slug=SLUG)
        q.seed("home_post", slug=SLUG, title="Language check", template="note", fields={"text": "QA language check"})
        q.tap_text(("Chats", "Чаты"), exact=True)
        open_bot_dm(q)
        q.see("Add to Home Screen", ocr="only", timeout=12)
        q.shot("button-english")
        q.flow_begin("RU-F3", "English → Русский: the stored post's button in Russian")
        back_to_chats(q)
        to_settings(q)
        open_language(q)
        pick(q, "Русский", "Язык")
        q.back()
        q.see("Настройки", exact=True, ocr="only", timeout=8)
        q.tap_text(("Чаты", "Chats"), exact=True)
        open_bot_dm(q)
        q.see("На экран", ocr="only", timeout=10)  # «На экран «Домой»»: OCR reads the inner quotes variously
        q.not_see("Add to Home Screen", ocr="only", timeout=2)
        q.shot("button-russian")
    finally:
        q.seed("home_remove", slug=SLUG)
        # Leave the lane in Russian for the scenarios after this one.
        if q.find("Settings", exact=True, ocr="only") or q.find("Chats", exact=True, ocr="only"):
            back_to_chats(q)
            to_settings(q)
            open_language(q)
            pick(q, "Русский", "Язык")
            q.back()
