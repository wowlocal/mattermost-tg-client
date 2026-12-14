"""Launch: the chat list shows, with the tab bar and the Apps button (REGRESSION.md ● launch)."""
META = {
    "id": "smoke/chat-list-launch",
    "title": "Launch shows the chat list",
    "flows": ["SMOKE-F1"],
    "tags": ["smoke"],
}


def run(q):
    q.flow_begin("SMOKE-F1", "launch")
    q.see(("Chats", "Чаты"), exact=True, timeout=15)
    q.see(id="relay-tabbar-accessory")
    q.shot("chat-list")
    q.step("Open Apps, then close it with a swipe down")
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    q.swipe("down", distance=0.5)
    q.not_see(("Pull up for all", "Потяните вверх"), ocr="only", timeout=3)
    q.see(("Chats", "Чаты"), exact=True)
