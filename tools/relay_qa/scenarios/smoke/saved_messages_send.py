"""Open Saved Messages, send a message, see it in the chat (REGRESSION.md ● send)."""
import time

META = {
    "start_at_chats": True,
    "id": "smoke/saved-messages-send",
    "title": "Send a message in Saved Messages",
    "flows": ["SMOKE-F2"],
    "tags": ["smoke", "ipad"],
}


def run(q):
    q.flow_begin("SMOKE-F2", "Saved Messages → type → send")
    q.step("Search for Saved Messages")
    q.screen()
    # The search field hides when the list is scrolled; the iPad's list is the left column.
    q.swipe("down", at=(0.18, 0.3) if q.screen_w >= 700 else None, distance=0.25)
    q.tap_text(("Search", "Поиск"))
    q.type("Saved")
    q.tap_text(("Saved Messages", "Избранное"))
    text = "smoke %d" % (time.time() % 100000)
    q.tap_text(("Message", "Сообщение"), exact=True)  # the composer field is not in the accessibility tree
    q.type(text)
    q.tap(("Send", "Отправить"), exact=True)
    q.see(text, timeout=10)
    q.shot("sent")
    q.back()
    q.see(("Chats", "Чаты"))
