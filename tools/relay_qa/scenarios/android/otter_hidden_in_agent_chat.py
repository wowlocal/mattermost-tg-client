"""Android, rc-4 (the owner: «когда мы зашли в виталика нет смысла показывать floating кнопку»): inside the chat with an
agent bot (its DM, a topic or thread of it) the otter is hidden: the chat shows what the agent does. It comes back where
it was when the person leaves; an ordinary chat keeps the top-corner visit (OTTE-015).

Flow: the chat list with the otter in a bottom corner → the agent's DM → no otter → back → the otter where it was →
Town Square → the otter at the top right."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import BOT, OTTER, chat_list, corner_of, drag_to, ensure_on, expect, open_town_square, otter, screen_size  # noqa: E402

META = {
    "id": "android/otter-hidden-in-agent-chat",
    "title": "Android: no otter inside an agent's chat; back on leaving; ordinary chats keep the top-corner visit",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F1"],
    "tags": ["android", "otter", "regression"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    o = ensure_on(q)
    w, h = screen_size(q)
    if corner_of(q, o) != "br":
        drag_to(q, o, w - 70, h * 0.8)
        o = otter(q)
    before = otter(q)
    q.log("chat list: otter at %.0f,%.0f (%s)" % (before.x, before.y, corner_of(q, before)))
    q.flow_begin("OTTER-F1", "the agent's chat: no otter")
    # The chat's row (drawn, read by OCR), never the tab bar's «Спросить <bot>» button (that opens the sheet).
    q.tap_text(BOT, exact=True, above=q.screen_h * 0.85)
    q.see(("Message", "Сообщение"), timeout=10)
    expect(q, q.find(BOT, ocr="only", above=q.screen_h * 0.12), "the agent's chat did not open (no «%s» in the header)" % BOT)
    time.sleep(1.2)
    q.not_see(id=OTTER, timeout=3)
    q.shot("agent-chat-no-otter")
    q.flow_begin("OTTER-F1", "leaving the agent's chat: the otter is back where it was")
    q.key("back")
    time.sleep(1.2)
    back = otter(q, timeout=6)
    expect(q, back is not None, "the otter did not come back on the chat list")
    q.log("back on the chat list: otter at %.0f,%.0f" % (back.x, back.y))
    expect(q, abs(back.x - before.x) < 6 and abs(back.y - before.y) < 6,
           "the otter came back elsewhere (%.0f,%.0f, was %.0f,%.0f)" % (back.x, back.y, before.x, before.y))
    q.flow_begin("OTTER-F1", "an ordinary chat: the otter visits the top right")
    open_town_square(q)
    time.sleep(1.5)
    top = otter(q, timeout=6)
    expect(q, top is not None and corner_of(q, top) == "tr", "in Town Square the otter is not at the top right (%s)" % (corner_of(q, top) if top else None))
    q.shot("ordinary-chat-otter-top")
    q.key("back")
