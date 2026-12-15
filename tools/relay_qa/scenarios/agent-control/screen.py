"""AC-SCR-F1: what the agent reads of the screen: a settings page, a thread (its root post id and title)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import BOT, chat_list, expect, open_chat, screen, ui  # noqa: E402

META = {"id": "agent-control/screen", "title": "ui_screen on Settings ▸ Notifications and in a thread",
        "spec": "docs/relay-agent-control.md", "flows": ["AC-SCR-F1"], "tags": ["agent-control"]}


def run(q):
    root = q.seed("person_post", message="Тред для экрана")["id"]
    chat_list(q)
    open_chat(q, BOT)
    ui(q, "ui_navigate", route={"to": "settings", "page": "notifications"})
    time.sleep(1.5)
    now = screen(q)
    expect(q, now.get("kind") == "settings" and now.get("page") == "notifications", "settings page not reported: %s" % now)
    q.back()
    time.sleep(1.0)
    ui(q, "ui_navigate", route={"to": "thread", "post": root})
    time.sleep(1.5)
    now = screen(q)
    expect(q, now.get("kind") == "thread" and now.get("post") == root, "thread not reported: %s" % now)
    q.see("Тред для экрана", timeout=5)
