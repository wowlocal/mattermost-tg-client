"""Saved Messages' info screen is not blank (rc-1 QA, old Telegram feature).

Found on 45a8f9d8ca: in Saved Messages, a tap on the title (or a tap on the title of the chat-list long-press preview)
opens a white screen with only ‹ and «Saved Messages», and a button cut off at the right edge: no shared media tabs
(Media, Links, Files, Voice…), nothing. Telegram opens the saved messages' info with those tabs.
"""
META = {
    "id": "chat/saved-messages-info",
    "title": "Saved Messages' info shows its content",
    "flows": ["CHAT-OLD-INFO"],
    "tags": ["chat", "regression"],
    "bugs": ["CHAT-021"],
}


def run(q):
    q.flow_begin("CHAT-OLD-INFO", "Saved Messages → tap the title")
    q.swipe("down", distance=0.25)
    q.tap_text(("Search", "Поиск"))
    q.type("Saved")
    q.tap_text(("Saved Messages", "Избранное"))
    q.see(("Send media", "Отправить медиа"), timeout=8)
    q.step("Tap the chat's title")
    q.tap(("Saved Messages", "Избранное"), type="Group")
    q.shot("saved-messages-info")
    q.see(("Media", "Медиа", "Links", "Ссылки", "Files", "Файлы", "Voice", "Голосовые", "No messages", "Нет сообщений"),
          ocr="only", timeout=6)
