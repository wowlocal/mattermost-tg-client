"""Android, HOME-001: the «На экран «Домой»» button under a bot's home-card announcement follows the app's language
when it is drawn, also on a message converted before the language changed."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_ac import chat_list, ui  # noqa: E402

META = {
    "id": "android/home-button-language",
    "title": "Android: Home card button posted while English reads «На экран «Домой»» after switching to Русский",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F1"],
    "tags": ["android", "home-widgets", "locale", "regression"],
    "platforms": ["android"],
    "bugs": ["HOME-001"],
}

SLUG = "qa-lang-button"
BOT = "Agent Browser"


def open_dm(q):
    """The bot's chat row (its title text: the tab bar's agent button is also «Agent Browser» in the tree)."""
    chat_list(q)
    q.tap_text(BOT, exact=True, index=0, below=q.screen_h * 0.2)
    time.sleep(2.5)


def run(q):
    # The language switch is setup here (agent control's language.app, as Settings ▸ Language sets it); what is under
    # test is how the stored message's button reads afterwards.
    ui(q, "ui_settings_set", id="language.app", value="en")
    time.sleep(3.0)
    try:
        q.seed("home_remove", slug=SLUG)
        q.seed("home_post", slug=SLUG, title="Language check", template="note", fields={"text": "QA language check"})
        open_dm(q)
        q.see(("Add to Home Screen", "ADD TO HOME SCREEN"), ocr="only", timeout=12)
        q.shot("button-english")
        q.flow_begin("HOME-F1", "English → Русский: the converted message's button in Russian")
        q.back()
        ui(q, "ui_settings_set", id="language.app", value="ru")
        time.sleep(4.0)
        open_dm(q)
        q.see("На экран", ocr="only", timeout=10)
        q.not_see(("Add to Home Screen", "ADD TO HOME SCREEN"), ocr="only", timeout=2)
        q.shot("button-russian")
    finally:
        q.seed("home_remove", slug=SLUG)
        # Back to the lane's language (its runs are Russian; the next scenarios match the app's words).
        ui(q, "ui_settings_set", id="language.app", value=q.variant.get("lang", "ru"))
