"""AC-NAV-F1: in the agent's DM the person asked to open a thread; the thread is pushed on the DM, and Back returns to
the DM."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import BOT, chat_list, expect, open_chat, screen, ui  # noqa: E402

META = {
    "id": "agent-control/nav-thread",
    "title": "Asked in the DM: the thread opens on top, Back returns",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F1"],
    "tags": ["agent-control", "navigation"],
}


def run(q):
    root = q.seed("person_post", message="Релиз QA: чек-лист выкладки")["id"]
    chat_list(q)
    open_chat(q, BOT)
    expect(q, screen(q).get("kind") in ("chat", "thread"), "the agent's DM is not open")
    out = ui(q, "ui_navigate", route={"to": "thread", "post": root})
    expect(q, out.get("ok") and out.get("outcome") == "opened", "navigate did not open: %s" % out)
    time.sleep(1.5)
    now = screen(q)
    expect(q, now.get("kind") == "thread" and now.get("post") == root, "not on the thread: %s" % now)
    q.see("Релиз QA", timeout=6)
    q.shot("thread-opened")
    q.back()
    time.sleep(1.2)
    expect(q, screen(q).get("title") != now.get("title"), "Back did not leave the thread")
