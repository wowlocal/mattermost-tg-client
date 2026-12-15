"""AC-NAV-F7: a deleted thread, an unknown destination, an unknown settings page: nothing moves."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import BOT, chat_list, expect, open_chat, screen, ui  # noqa: E402

META = {"id": "agent-control/nav-not-found", "title": "Deleted thread, bad route, unknown page",
        "spec": "docs/relay-agent-control.md", "flows": ["AC-NAV-F7"], "tags": ["agent-control", "navigation"]}


def run(q):
    root = q.seed("person_post", message="Удалённый тред")["id"]
    q.seed("person_delete", post_id=root)
    chat_list(q)
    open_chat(q, BOT)
    before = screen(q)
    expect(q, ui(q, "ui_navigate", route={"to": "thread", "post": root}).get("error") == "not_found", "deleted thread opened")
    expect(q, ui(q, "ui_navigate", route={"to": "moon"}).get("error") in ("bad_route", "bad_args"), "bad route accepted")
    expect(q, ui(q, "ui_navigate", route={"to": "settings", "page": "nope"}).get("error") == "not_found", "unknown page accepted")
    time.sleep(1.0)
    expect(q, screen(q).get("channel") == before.get("channel"), "the screen moved")
