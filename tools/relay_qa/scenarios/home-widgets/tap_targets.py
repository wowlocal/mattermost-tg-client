"""HOME-F8 — tap targets: a card whose link is the bot chat → Relay opens that DM; link `url` → Relay's browser at the
page → still true: back returns to the chat list (not a blank screen); it works from a terminated Relay. (Apps
widgets as sources are P2b, review 8; an `app:` link is opened when the bot has an app.)"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import find_widget, frontmost_is_relay, open_widget, place, start, to_page  # noqa: E402

META = {
    "id": "home-widgets/tap-targets",
    "title": "Widget taps open the bot's chat or Relay's browser, from a terminated app; back is the chat list",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F8"],
    "tags": ["home-widgets", "ipad"],
}

CHAT = ("chatcard", "Чат с ботом", "stat", {"value": "5", "caption": "новых задач"}, "💬")
URL = ("urlcard", "Страница DNS", "stat", {"value": "RTX", "caption": "цена"}, "🌐")


def run(q):
    q.seed("home_reset")
    q.seed("home_post", slug=CHAT[0], title=CHAT[1], template=CHAT[2], fields=CHAT[3], visual=CHAT[4], link="chat")
    q.seed("home_post", slug=URL[0], title=URL[1], template=URL[2], fields=URL[3], visual=URL[4],
           link="http://127.0.0.1:8895/dns.html")
    from _hw_common import remove_all, wait_catalog  # noqa: E402
    remove_all(q)
    q.launch()
    q.check(wait_catalog(q, "urlcard"), "Relay has both cards")
    place(q, CHAT[1], "s")
    place(q, URL[1], "s")

    q.flow_begin("HOME-F8", "tap the chat card with Relay terminated")
    q.d.op("terminate")
    q.log("TERMINATE Relay")
    pg, i = find_widget(q, "Чат с")
    q.check(pg is not None, "the chat card's widget is on page %s" % pg)
    to_page(q, pg, exact=True)
    open_widget(q, i)
    time.sleep(3)
    q.check(frontmost_is_relay(q), "Relay opened")
    q.see(("Отправить медиа", "Attach Media", "Send Media"), type="Button", timeout=12)
    q.see("Agent Browser", timeout=5)
    q.shot("opened-chat")
    q.back()
    q.see(q.L("Chats", "Чаты"), ocr="only", timeout=8)
    q.see("Agent Browser", timeout=5)
    q.shot("back-chat-list")

    q.step("Tap the URL card (Relay in the background)")
    pg, i = find_widget(q, "Страница")
    q.check(pg is not None, "the URL card's widget is on page %s" % pg)
    to_page(q, pg, exact=True)
    open_widget(q, i)
    time.sleep(3)
    q.check(frontmost_is_relay(q), "Relay opened")
    q.see("RTX 5070", timeout=15)
    q.shot("opened-browser")
