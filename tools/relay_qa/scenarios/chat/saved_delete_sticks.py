"""A message deleted in Saved Messages stays deleted (rc-1 QA, old Telegram feature on Mattermost).

Found on 45a8f9d8ca: long-press your message in Saved Messages → Delete → «Delete from Saved Messages»: it vanishes,
but the server never deletes the post (Mattermost search still finds it, delete_at 0), and it is back after a relaunch
(and on the person's other devices); the chat list's preview shows it too. The same «Delete for everyone» in Town Square works.
"""
import sys
import os
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import tap_search  # noqa: E402

META = {
    "id": "chat/saved-delete-sticks",
    "title": "A message deleted in Saved Messages does not come back",
    "flows": ["CHAT-OLD-DELETE"],
    "tags": ["chat", "regression"],
    "bugs": ["CHAT-023"],
}


def _open_saved(q):
    q.swipe("down", distance=0.25)
    tap_search(q)
    q.type("Saved")
    q.tap_text(("Saved Messages", "Избранное"))
    q.see(("Send media", "Отправить медиа"), timeout=8)


def run(q):
    q.flow_begin("CHAT-OLD-DELETE", "send, delete, reopen")
    _open_saved(q)
    token = "del%d" % (time.time() % 100000)
    q.tap_text(("Message", "Сообщение"), exact=True)
    q.type(token)
    q.tap(("Send", "Отправить"), exact=True)
    q.see(token, timeout=10)
    mine = [e for e in q.find(("Your message", "Ваше сообщение")) if token in (e.value or "")]
    q.check(bool(mine), "the message is on screen")
    q.step("Long-press it → Delete → Delete from Saved Messages")
    q.d.op("tap", x=mine[-1].cx, y=mine[-1].cy, hold=1.0)
    q.real_inputs += 1
    q.tap_text(("Delete", "Удалить"), exact=True)
    q.tap_text(("Delete from Saved", "Удалить из Избранного", "Delete for me", "Удалить у меня"))
    q.not_see(token, timeout=4)
    q.step("Leave the chat; relaunch Relay (the server's copy comes back on the next sync); open Saved Messages again")
    q.back()
    time.sleep(3)
    q.launch()
    q.see(("Chats", "Чаты"), exact=True, ocr="only", timeout=20)
    time.sleep(3)
    q.not_see(token, timeout=2, ocr="only")   # the chat list's preview
    q.shot("chat-list-after-delete")
    _open_saved(q)
    time.sleep(2)
    q.not_see(token, timeout=4)
    q.shot("saved-after-reopen")
