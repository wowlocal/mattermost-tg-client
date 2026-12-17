"""OTTER-F7: in Town Square, long-press the otter → «Спросить про этот экран» → the sheet with «Контекст · Чат: Town
Square» and «Что на этом экране?» in its composer → send → the post carries the chat as its screen context."""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "agent-control"))
from _otter_common import H, OTTER, close_sheet, expect, menu_open, open_chat, otter, reset, to_root  # noqa: E402
from _qa_common import mine_since, now_ms  # noqa: E402

META = {"id": "otter/ask-screen", "title": "«Спросить про этот экран» opens the sheet with the screen and the question",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F7"], "tags": ["otter", "agent-control"],
        "surfaces": [OTTER, "relay-agent-sheet"]}


def run(q):
    reset(q)
    to_root(q, "chats")
    open_chat(q, "Town Square")
    H(q)
    q.flow_begin("OTTER-F7", "ask about this screen")
    menu_open(q)
    q.tap_text(q.L("Ask About This", "Спросить про этот"))  # the row wraps onto two lines
    time.sleep(2.2)
    q.see(id="relay-agent-sheet", timeout=6)
    question = q.L("What's on this screen?", "Что на этом экране?")
    deadline = time.time() + 5
    typed = False
    while time.time() < deadline and not typed:
        typed = any(question[:10] in (e.value or "") for e in q.find(type="TextArea"))
        time.sleep(0.4)
    expect(q, typed, "the question is not in the sheet's composer")
    q.shot("asked")
    t0 = now_ms()
    sends = [e for e in q.find(("Send", "Отправить"), exact=True, type="Button") if e.w > 20 and e.h > 20]
    expect(q, bool(sends), "no Send button with the question typed")
    q.tap_xy(sends[0].cx, sends[0].cy, "Send (%s)" % sends[0].label)
    time.sleep(2.0)
    posts = [p for p in mine_since(q, t0 - 3000) if question[:10] in (p.get("message") or "")]
    expect(q, bool(posts), "the question did not reach the server")
    props = posts[0].get("props") or {}
    rc = props.get("relay_context") or {}
    if isinstance(rc, str):
        rc = json.loads(rc)
    scr = rc.get("screen") or props.get("relay_screen") or {}
    if isinstance(scr, str):
        scr = json.loads(scr)
    under = scr.get("under") or scr
    q.log("screen context: %s" % json.dumps(scr, ensure_ascii=False)[:300])
    expect(q, under.get("kind") == "chat", "the question's screen context is not the chat (%r)" % under.get("kind"))
    q.shot("sent")
    close_sheet(q)
    otter(q)
    to_root(q, "chats")
