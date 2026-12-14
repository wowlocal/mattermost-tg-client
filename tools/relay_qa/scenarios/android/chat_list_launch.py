"""Android: launch shows the chat list, connected (no «Connecting...»), and a chat opens and closes with Back."""
META = {
    "id": "android/chat-list-launch",
    "title": "Android launch shows the chat list",
    "flows": ["SMOKE-A1"],
    "tags": ["smoke-android"],
    "platforms": ["android"],
}


def run(q):
    q.flow_begin("SMOKE-A1", "launch")
    q.see(("All Chats", "Все чаты"), timeout=20)
    q.not_see(("Connecting", "Соединение"), timeout=15)
    q.shot("chat-list")
    q.step("Open Town Square from the list and go back")
    q.tap_text("Town Square", index=0)  # chat rows are drawn, not in the uiautomator tree
    q.see(("Message", "Сообщение"), timeout=8)
    q.shot("chat")
    q.d.op("button", name="back")
    q.real_inputs += 1
    q.see(("All Chats", "Все чаты"), timeout=8)
