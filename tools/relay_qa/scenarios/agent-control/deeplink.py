"""AC-NAV-F8: a relay://go link in a message opens its place (pushed on the chat)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, open_chat, screen  # noqa: E402

META = {"id": "agent-control/deeplink", "title": "relay://go?to=settings&page=appearance opens Appearance",
        "spec": "docs/relay-agent-control.md", "flows": ["AC-NAV-F8"], "tags": ["agent-control", "navigation"]}


def run(q):
    q.seed("person_post", message="Ссылка: relay://go?to=settings&page=appearance")
    chat_list(q)
    open_chat(q, "Town Square")
    q.tap_text("relay://go?to=settings&page=appearance")
    time.sleep(1.5)
    now = screen(q)
    expect(q, now.get("kind") == "settings" and now.get("page") == "appearance", "the link did not open Appearance: %s" % now)
    q.shot("deeplink-appearance")
