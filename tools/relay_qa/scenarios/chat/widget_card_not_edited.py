"""GenUI UX review r3/r4 (GENU-210, minor, parity, iOS + Android): a bot's widget card (`props.relay_widget`) that the
bot updates (its caption patched when a button is tapped or the state settles: «✓ Отправлено @bob», «– Отменено»)
shows «изменено» / «edited» by its time. Telegram never marks a bot's inline-keyboard answers as edited; the update is
how the card works, not a change of what someone said.

Flow: the dev bot posts a plain message and edits it, then posts a widget card and updates its caption → the person
opens the bot's DM → still true: the card shows no «изменено», while the plain edited message still does (the mark is
hidden only for the bot's widget cards).
"""
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "android"))
from _chat_common import open_bot_dm  # noqa: E402
from _home_android import open_chat as android_open_chat  # noqa: E402

META = {
    "id": "chat/widget-card-not-edited",
    "title": "A bot's widget card updated by the bot shows no «изменено»; a plain edited message still does",
    "spec": "docs/relay-telegram-widgets.md",
    "flows": [],
    "tags": ["chat", "regression"],
    "bugs": ["GENU-210"],
    "platforms": ["ios", "android"],
}

EDITED = ("edited", "изменено")
WIDGET_HTML = ("<!doctype html><html><body style=\"margin:0;font:15px -apple-system,sans-serif\">"
               "<div style=\"padding:12px\"><b>QA card</b><div>Status: done</div></div></body></html>")


def run(q):
    tag = time.strftime("%H%M%S")
    plain_text = "QA plain %s" % tag
    card_text = "QA card %s" % tag
    q.step("The bot posts a plain message and edits it (the control: an edit the person should see)")
    plain = q.seed("bot_post", message=plain_text + " draft")
    q.seed("bot_edit", id=plain["id"], message=plain_text)
    q.step("The bot posts a widget card and updates its caption, as a tap settles it")
    card = q.seed("bot_post", message=card_text + " pending",
                  props={"relay_widget": {"v": 1, "html": WIDGET_HTML, "width": 0, "height": 120}})
    time.sleep(1.0)
    q.seed("bot_edit", id=card["id"], message=card_text + " sent")
    q.seed("wait", seconds=2.0)
    if q.d.platform == "android":
        android_open_chat(q)
    else:
        open_bot_dm(q)
    # The DM opens at its first unread message: scroll down to the newest, as a person does.
    for _ in range(12):
        if q.find(card_text + " sent", ocr="only"):
            break
        q.swipe("up", at=(0.5, 0.55), distance=0.5, settle=0.8)
    q.see(card_text + " sent", ocr="only", timeout=20)
    plain_line = q.see(plain_text, ocr="only", timeout=10)
    # The caption in the chat, under the plain message: on the iPad the chat list beside it previews the same words.
    captions = [e for e in q.find(card_text + " sent", ocr="only") if e.cy > plain_line.cy]
    q.check(bool(captions), "the card's caption is under the plain message")
    caption = captions[-1]
    q.shot("card-and-plain")
    q.log("plain at y %.0f, card caption at y %.0f" % (plain_line.cy, caption.cy))
    # The control: the plain message above the card carries the mark (between its text and the card).
    q.see(EDITED, ocr="only", below=plain_line.cy - 20, above=caption.cy - 30, timeout=4)
    # The card: from its caption down to the composer, no mark.
    q.not_see(EDITED, ocr="only", below=caption.cy - 6, timeout=2)
