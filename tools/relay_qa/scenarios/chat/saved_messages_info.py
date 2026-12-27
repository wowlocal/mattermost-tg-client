"""Saved Messages' title never opens a blank info screen (rc-1 QA, old Telegram feature).

Found on 45a8f9d8ca: in Saved Messages, a tap on the title (or a tap on the title of the chat-list long-press preview)
opens a white screen with only ‹ and «Saved Messages», and a button cut off at the right edge: no shared media tabs
(Media, Links, Files, Voice…), nothing. Saved Messages' info is Telegram's media-only screen: its shared media tabs and
nothing else. Telegram makes the title inert while there is no shared media to show (`hasPeerInfo`), but the glass
title (ChatTitleComponent) took the tap anyway, so an empty Saved Messages opened an empty screen (CHAT-021).

Post-conditions: with no shared media the tap leaves the chat as it was (Telegram's inert title); with a link sent,
the tap opens the info with its «Links» tab.
"""
import sys
import os
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import tap_search  # noqa: E402

META = {
    "id": "chat/saved-messages-info",
    "title": "Saved Messages' title opens its shared media, never a blank screen",
    "flows": ["CHAT-OLD-INFO"],
    "tags": ["chat", "regression", "ipad"],
    "bugs": ["CHAT-021"],
}


def _open_saved(q):
    q.swipe("down", distance=0.25)
    tap_search(q)
    q.type("Saved")
    q.tap_text(("Saved Messages", "Избранное"))
    q.see(("Send media", "Отправить медиа"), timeout=8)


def run(q):
    q.flow_begin("CHAT-OLD-INFO", "Saved Messages → tap the title")
    q.step("SETUP: an empty Saved Messages (no shared media)")
    q.seed("saved_clear")
    time.sleep(3)
    _open_saved(q)
    time.sleep(3)   # the title's «has shared media» answer settles
    q.step("Tap the title of an empty Saved Messages: nothing to show, the chat stays")
    q.tap(("Saved Messages", "Избранное"), type="Group")
    time.sleep(2)
    q.shot("saved-empty-title-tapped")
    q.see(("Send media", "Отправить медиа"), timeout=4)
    # iPad: the chat list's search (left column) has its own «Медиа · Ссылки» filter tabs; only the chat's column counts.
    left = q.screen_w * 0.4 if q.screen_w >= 700 else -1
    tabs = [t for t in q.find(("Links", "Ссылки", "Media", "Медиа"), ocr="only") if t.cx > left]
    q.check(not tabs, "no shared-media tabs after a tap on an empty Saved Messages' title: %s" % [t.label for t in tabs])

    q.step("Send a link, then tap the title: the info shows its Links tab")
    q.tap_text(("Message", "Сообщение"), exact=True)
    token = "saved%d" % (time.time() % 100000)
    q.type("%s https://example.com/%s" % (token, token))
    q.tap(("Send", "Отправить"), exact=True)
    q.see(token, timeout=10)
    time.sleep(3)
    q.tap(("Saved Messages", "Избранное"), type="Group")
    q.shot("saved-messages-info")
    q.see(("Links", "Ссылки"), ocr="only", timeout=8)
    q.see("example.com", ocr="only", timeout=4)
