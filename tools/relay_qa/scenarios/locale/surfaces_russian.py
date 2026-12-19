"""On a Russian iPhone every surface reads Russian: the chat list, a chat and its message menu, Settings, Apps and the
browser (docs/relay-ru-locale.md RU-F1 after login, RU-F5). Needs a chat with bob (the ru-test account)."""
META = {
    "id": "locale/surfaces-russian",
    "title": "Chat list, chat, message menu, Settings, Apps and browser in Russian",
    "flows": ["RU-F1", "RU-F5"],
    "tags": ["locale"],
}

ENGLISH_CHROME = ["Chats", "Settings", "Edit", "Search", "Message", "Reply", "Copy", "Forward", "Delete", "Select",
                  "Apps", "Browser", "Search or address"]


import os  # noqa: E402
import sys  # noqa: E402
import time  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _locale_common import ipad, tab_bar  # noqa: E402


def no_english(q, words):
    for word in words:
        q.not_see(word, exact=True, ocr="only", timeout=0.5)


def run(q):
    q.flow_begin("RU-F1", "a Russian iPhone shows Russian")
    q.see("Чаты", exact=True, ocr="only", timeout=15)
    if not ipad(q):                           # the iPad's tab bar has icons only (no titles to read)
        q.see("Настройки", exact=True, ocr="only")
    no_english(q, ["Chats", "Settings", "Edit", "Search"])
    q.shot("chat-list")

    q.flow_begin("RU-F5", "chat, message menu, Settings, Apps, browser")
    if q.find("bob", exact=True, ocr="only"):
        q.tap_text("bob", exact=True)
        q.see("Сообщение", ocr="only", timeout=8)
        q.shot("chat")
        q.long_press("Привет! Посмотри", ocr="only")
    else:
        # A lane without the ru-test chat (rc-1's qa-rc): the person's own Saved Messages and their newest message
        q.tap_text("Избранное", exact=True)
        q.see("Сообщение", ocr="only", timeout=8)
        q.shot("chat")
        # Not a message that is only a link (saved-messages-info leaves «https://example.com/savedNNN»): a hold on it
        # opens the link's menu, not the message's (final3).
        mine = [e for e in q.find("Ваше сообщение") if not (e.value or "").strip().startswith("http")]
        if not mine:
            q.tap_text("Сообщение", exact=True)
            q.paste("Привет, это проверка меню")
            time.sleep(0.8)
            q.tap("Отправить", exact=True)
            time.sleep(2.0)
            mine = [e for e in q.find("Ваше сообщение") if not (e.value or "").strip().startswith("http")]
        q.check(bool(mine), "a message of the person's is on screen")
        # Near the bubble's left edge, not its centre: the newest message may hold a link there (saved-messages-info
        # sends «savedNNN https://…»), and a hold on a link opens the link's menu instead of the message's.
        q.d.op("tap", x=mine[-1].x + 24, y=mine[-1].cy, hold=1.0)
        q.real_inputs += 1
    q.see("Ответить", ocr="only")
    q.see("Копировать", ocr="only")
    no_english(q, ["Reply", "Copy", "Forward", "Delete", "Select"])
    q.shot("message-menu")
    q.tap_xy(200, 90, "outside the menu: dismiss")
    q.back()
    tab_bar(q, "Settings", "Настройки")
    q.see("Изм.", exact=True, ocr="only")
    q.shot("settings")
    q.tap(id="relay-tabbar-accessory")
    q.see("Приложения", ocr="only", timeout=6)
    q.shot("apps")
    q.tap_text(("Браузер",), exact=True)
    q.see(id="relay-browser-start-page", timeout=10)
    q.see("Поиск или адрес", ocr="only")
    no_english(q, ["Search or address", "Browser"])
    q.shot("browser-start-page")
