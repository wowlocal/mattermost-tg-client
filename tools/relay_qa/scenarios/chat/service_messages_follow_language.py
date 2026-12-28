"""Regression CHAT-028: Mattermost service messages (a member joined, left) read in Telegram's language of the moment,
as Telegram's own service messages do: messages synced while Telegram was English read in Russian after Settings ›
Язык › Русский. On rc-2 they kept the language of their sync («qa-ac-android joined the channel.» beside newer
«… вступил(а) в канал.»).

The story: Telegram's language is English; in a channel of the person's, another member (the dev server's own joiner,
never a seed user) joins and leaves; the app syncs both messages in English. The person switches Telegram to Русский:
the chat and its chat-list preview read «вступил(а) в канал» and «покинул(а) канал», no English left. The lane's
language is put back at the end."""
import datetime
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "locale"))
from _locale_common import open_language, pick, tab_bar, to_settings  # noqa: E402

META = {
    "id": "chat/service-messages-follow-language",
    "title": "Join/leave service messages switch to Russian with Telegram's language",
    "spec": "docs/relay-ru-locale.md",
    "flows": [],
    "tags": ["chat", "regression", "l10n", "ipad"],
    "bugs": ["CHAT-028"],
}

EN = ("joined the channel", "left the channel")
RU = ("вступил(а) в канал", "покинул(а) канал")


def set_language(q, name, title, chats):
    to_settings(q)
    open_language(q)
    pick(q, name, title)
    q.back()
    tab_bar(q, "Chats", "Чаты")
    q.see(chats, exact=True, ocr="only", timeout=8)


def open_chat(q, display_name):
    """The channel's row by its number (OCR reads «l10n» as «I10n» now and then). Other lanes post in shared channels
    meanwhile and the rows move: the chat's own title must read the number, else back and again."""
    q.step("Open «%s» from the chat list" % display_name)
    number = display_name.split()[-1]
    for attempt in range(3):
        if not q.wait_for(number, ocr="only", timeout=4, below=140):
            # A new chat arriving on top can land under the bar (the list keeps its offset): back to the list's top.
            q.swipe("down", at=(0.5, 0.45), distance=0.3)
        q.tap_text(number, timeout=15, below=140)
        time.sleep(2.0)
        if q.wait_for(number, ocr="only", timeout=3, above=140):
            q.see(number, ocr="only", timeout=1, above=140)
            return
        q.log("(a row moved under the tap: back to the list, attempt %d)" % (attempt + 1))
        q.back()
        time.sleep(1.0)
    q.fail("the chat «%s» did not open" % display_name)


def run(q):
    q.launch()
    started_english = bool(q.wait_for("Chats", exact=True, ocr="only", timeout=10))
    q.log("the lane's Telegram language: %s" % ("English" if started_english else "Русский"))
    stamp = datetime.datetime.now().strftime("%H%M%S")
    room = q.seed("person_channel", name="qa-l10n-%s" % stamp, display_name="QA l10n %s" % stamp)
    try:
        if not started_english:
            q.step("Telegram's language: English")
            set_language(q, "English", "Language", "Chats")
        q.step("Another member joins the person's channel and leaves it (server side); the app syncs it in English")
        q.seed("joiner_join_leave", channel=room["id"])
        q.seed("wait", seconds=4.0)
        open_chat(q, room["display_name"])
        q.see(EN[0], ocr="only", timeout=15)
        q.see(EN[1], ocr="only", timeout=5)
        q.shot("service-messages-en")
        q.back()

        q.step("Settings › Language › Русский")
        set_language(q, "Русский", "Язык", "Чаты")
        q.step("The chat list's preview of the channel: Russian")
        # The iPad's 320 pt list column cuts the preview «…покинул(…»: its Russian verb is enough there.
        q.see(RU[1] if q.screen_w < 700 else "покинул(", ocr="only", timeout=8)
        q.shot("chat-list-ru")
        open_chat(q, room["display_name"])
        q.see(RU[0], ocr="only", timeout=10)
        # The verb is enough: OCR reads «(а)» as a Latin «(a)» now and then (rc-3 r7: the line was there, Russian).
        q.see("покинул", ocr="only", timeout=5)
        q.not_see(EN[0], ocr="only", timeout=2)
        q.not_see(EN[1], ocr="only", timeout=1)
        q.shot("service-messages-ru")
        q.back()
    finally:
        try:
            q.seed("person_archive_channel", channel=room["id"])
        except Exception:  # noqa: BLE001 - the original failure is what matters
            pass
        if started_english:
            try:
                q.step("Back to the lane's language: English")
                set_language(q, "English", "Language", "Chats")
            except Exception:  # noqa: BLE001 - the original failure is what matters
                pass
        else:
            q.launch()
            if not q.wait_for("Чаты", exact=True, ocr="only", timeout=10):
                try:
                    q.step("Back to the lane's language: Русский")
                    set_language(q, "Русский", "Язык", "Чаты")
                except Exception:  # noqa: BLE001 - the original failure is what matters
                    pass
