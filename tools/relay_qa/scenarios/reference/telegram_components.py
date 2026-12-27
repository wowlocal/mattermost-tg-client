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
    "run_on": {"size": ["default", "small", "large"]},   # phone captures (tab titles, the phone's search); the iPad's own set is not written yet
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
    q.step("Tap the preview: Telegram opens the chat")
    # The preview's body (a fixed point missed the preview on taller phones and dismissed the menu; its title opens
    # the chat's info, not the chat): a point well under the preview's title
    title = q.find(("Saved Messages", "Избранное"), exact=True, ocr="only")
    q.check(bool(title), "the preview shows the chat's title")
    q.tap_xy(title[0].cx, title[0].cy + 250, "the context menu's chat preview, under its title")
    q.see(("Send media", "Отправить медиа"))
    q.shot("saved-messages-chat")
    q.tap(("Send media", "Отправить медиа"), exact=True)
    q.shot("attach-sheet", settle=1.2)
