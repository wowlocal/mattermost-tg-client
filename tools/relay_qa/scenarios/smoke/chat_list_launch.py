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
    title = q.see(("Apps", "Приложения"), ocr="only")
    # Drag the sheet itself down by its title, as a person does: with few apps (a fresh account) the drawer is short
    # and the middle of the screen is the dimmed chat list, which a drag does not move.
    q.swipe("down", at=title, distance=0.4)
    q.not_see(("Pull up for all", "Потяните вверх"), ocr="only", timeout=3)
    q.see(("Chats", "Чаты"), exact=True)
