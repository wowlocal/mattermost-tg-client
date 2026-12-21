"""Android, OTTER-F7 (ask about this screen): on Town Square, the otter's «Спросить про этот экран» opens the agent's
sheet with the chat as context and «Что на этом экране?» in the composer; sent, the post carries the screen
(Android: props.relay_screen.kind = chat, rc-2's key)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import (MENU_ASK, OTTER, WHATS_HERE, chat_list, ensure_on, expect, open_town_square,  # noqa: E402
                            place_top_right, screen)

META = {
    "id": "android/otter-ask-screen",
    "title": "Android: «Ask About This Screen» from the otter sends the question with the chat as context",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F7"],
    "tags": ["android", "otter", "agent-control"],
    "platforms": ["android"],
}

CONTEXT = ("Chat: Town Square", "Чат: Town Square")
SEND = ("Send", "Отправить")


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    open_town_square(q)
    since = q.seed("server_time")["ms"]
    q.flow_begin("OTTER-F7", "«Спросить про этот экран» on a chat")
    q.long_press(id=OTTER)
    q.tap(MENU_ASK, ocr="only", timeout=4)
    q.see(CONTEXT, timeout=5, ocr="only")   # first: the toast is up for about 3 s
    expect(q, screen(q).get("kind") == "agent_sheet", "the sheet did not open")
    fields = " ".join(e.label + " " + e.value for e in q.find(type="TextField"))
    expect(q, any(w in fields for w in WHATS_HERE), "the question is not in the composer: %r" % fields)
    q.shot("ask-screen")
    # The keyboard comes up a moment after the prefill: let it settle (focus the field), then Send where it is now.
    q.tap(type="TextField")
    time.sleep(2.0)
    send = q.wait_for(SEND, timeout=4)
    expect(q, bool(send), "no Send button")
    e = send[0]
    # Telegram-Android's Send view is wider than its circle (the right end): a tap on its middle does nothing.
    q.tap_xy(e.x + e.w - 22, e.cy, "Send: the circle at the right end of its view")
    time.sleep(4.0)
    posts = [p for p in q.seed("dm_posts", n=5, since_ms=since).get("posts", []) if p.get("mine")]
    sent = next((p for p in posts if any(w in (p.get("message") or "") for w in WHATS_HERE)), None)
    expect(q, sent is not None, "the question was not posted: %s" % posts[:2])
    props = sent.get("props") or {}
    shown = props.get("relay_screen") or (props.get("relay_context") or {}).get("screen") or {}
    expect(q, shown.get("kind") == "chat", "the post does not carry the chat as its screen: %s" % props)
    q.shot("sent")
    q.tap(("Go back", "Назад"), exact=True)
    time.sleep(1.5)
    q.key("back")
    time.sleep(0.8)
    chat_list(q)
