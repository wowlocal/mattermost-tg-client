"""AC-NAV-F2: `to: message, post` → the post's chat opens scrolled to it, the bubble on screen (Telegram's jump
highlight), pushed on the DM: Back returns to the DM."""
import os
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import BOT, close_bar_if_any, expect, hold, screen, to_root, ui  # noqa: E402

META = {
    "id": "agent-control/nav-message",
    "title": "Navigate to a message: its chat opens at it",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F2"],
    "tags": ["agent-control", "navigation"],
}


def run(q):
    tag = uuid.uuid4().hex[:5]
    target = q.seed("person_post", message="Сообщение для перехода %s" % tag)
    for i in range(14):  # the target scrolls out of the chat's first screen
        q.seed("person_post", message="Заполнитель %s · %d" % (tag, i + 1))
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    q.tap(BOT)
    time.sleep(1.8)
    dm = screen(q)
    expect(q, dm.get("kind") in ("chat", "thread"), "the agent's DM is not open: %s" % dm)
    q.flow_begin("AC-NAV-F2", "the agent opens the message")
    out = ui(q, "ui_navigate", route={"to": "message", "post": target["id"]})
    expect(q, out.get("ok") and out.get("outcome") == "opened", "navigate did not open: %s" % out)
    time.sleep(1.2)
    q.shot("message-jump")  # the flash, mid-way
    hit = q.see("Сообщение для перехода %s" % tag, timeout=6)
    expect(q, 80 < hit.cy < q.screen_h - 60, "the message is not in view: %r" % hit)
    now = screen(q)
    expect(q, now.get("kind") in ("chat", "thread") and now.get("channel") == target["channel_id"],
           "not in the post's chat: %s" % now)
    q.shot("message-opened")
    q.back()
    time.sleep(1.2)
    back = screen(q)
    expect(q, back.get("channel") == dm.get("channel"), "Back did not return to the DM: %s" % back)
