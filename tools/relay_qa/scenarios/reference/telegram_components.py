"""Telegram reference captures for the parity review (docs/agents/ux-reviewer.md): native screens of the fork, in the
run's variant. Not a test of Relay's features; it asserts only that each reference screen was reached.

States: settings-list (ItemList), chat-context-menu (ContextController with preview), attach-sheet (attachment menu),
saved-messages-chat (chat, composer, bubbles).
"""
META = {
    "id": "reference/telegram-components",
    "title": "Native Telegram screens for side-by-side parity review",
    "flows": [],
    "tags": ["reference"],
}


def run(q):
    q.step("Settings tab: an ItemList screen")
    q.tap_text(("Settings", "Настройки"), exact=True)
    q.see(("Settings", "Настройки"))
    q.shot("settings-list")
    q.tap_text(("Chats", "Чаты"), exact=True)
    q.step("Long-press a chat: ContextController with preview")
    q.swipe("down", distance=0.25)
    q.tap_text(("Search", "Поиск"))
    q.type("Saved")
    q.long_press(("Saved Messages", "Избранное"), ocr="only")
    q.shot("chat-context-menu")
    q.swipe("down", distance=0.3)
    q.step("Saved Messages chat and its attachment menu")
    q.tap_text(("Saved Messages", "Избранное"))
    q.see(("Send media", "Отправить медиа"))
    q.shot("saved-messages-chat")
    q.tap(("Send media", "Отправить медиа"), exact=True)
    q.shot("attach-sheet", settle=1.2)
