"""Deleting the only reply of a message takes its «1 Reply» away (rc-1 QA, old Telegram feature on Mattermost threads).

Found on 45a8f9d8ca: Saved Messages → reply to a message → delete the reply («Delete from Saved Messages»): the
original keeps «1 Reply ›», also after leaving and opening the chat again; tapping it opens a thread whose title is an
empty pill and which says «No replies yet».
"""
import sys
import os
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import tap_search  # noqa: E402

META = {
    "id": "chat/delete-only-reply",
    "title": "Deleting the only reply removes «1 Reply»",
    "flows": ["CHAT-OLD-REPLY"],
    "tags": ["chat", "regression"],
    "bugs": ["CHAT-020"],
}


def _mine(q, token):
    return [e for e in q.find(q.L("Your message", "Ваше сообщение")) if token in (e.value or "")]


def run(q):
    q.flow_begin("CHAT-OLD-REPLY", "reply to a message, then delete the reply")
    q.step("SETUP: an empty Saved Messages")
    q.seed("saved_clear")
    time.sleep(3)
    q.step("Open Saved Messages through search")
    q.swipe("down", distance=0.25)
    tap_search(q)
    q.type("Saved")
    q.tap_text(("Saved Messages", "Избранное"))
    token = "thread%d" % (time.time() % 100000)
    q.tap_text(("Message", "Сообщение"), exact=True)
    q.type(token)
    q.tap(("Send", "Отправить"), exact=True)
    q.see(token, timeout=10)
    q.step("Long-press it → Reply → send a reply")
    q.check(bool(_mine(q, token)), "the message is on screen")
    e = _mine(q, token)[0]
    h0 = e.h          # the bubble without a replies footer
    q.d.op("tap", x=e.cx, y=e.cy, hold=1.0)
    q.real_inputs += 1
    q.tap_text(("Reply", "Ответить"), exact=True)
    q.type("answer " + token)
    q.tap(("Send", "Отправить"), exact=True)
    q.see(("1 Reply", "1 ответ"), ocr="only", timeout=10)
    q.check(_mine(q, token)[0].h > h0 + 20, "the original grew its «1 Reply» footer")
    q.shot("one-reply")
    q.step("Long-press the reply → Delete → Delete from Saved Messages")
    r = [x for x in q.find(q.L("Your message", "Ваше сообщение")) if ("answer " + token) in (x.value or "")]
    q.check(bool(r), "the reply is on screen")
    q.d.op("tap", x=r[-1].cx, y=r[-1].cy, hold=1.0)
    q.real_inputs += 1
    q.tap_text(("Delete", "Удалить"), exact=True)
    # The iPad's narrow menu wraps «Удалить из / Избранного» onto two lines: its first line is enough.
    q.tap_text(("Delete from Saved", "Удалить из Избранного", "Delete for me", "Удалить у меня", "Удалить из", "Delete from"))
    q.not_see("answer " + token, timeout=4)
    q.step("The original has no reply left: no «1 Reply»")
    time.sleep(2)
    now = _mine(q, token)
    q.check(bool(now) and now[0].h <= h0 + 4,
            "the original lost its «1 Reply» footer (bubble %s pt high, %s pt before the reply)"
            % (now[0].h if now else "?", h0))
    q.shot("reply-deleted")
    q.step("Leave the chat and open it again: still no «1 Reply», the reply does not come back")
    q.back()
    time.sleep(1)
    q.swipe("down", distance=0.25)
    tap_search(q)
    q.type("Saved")
    q.tap_text(("Saved Messages", "Избранное"))
    q.see(token, timeout=10)
    time.sleep(2)
    q.not_see("answer " + token, timeout=2)
    q.not_see(("1 Reply", "1 ответ"), ocr="only", timeout=2)
    q.shot("reply-deleted-reopened")
