"""AC-NAV-F8: a relay://go link in a message (a Markdown link, as the agent writes it) opens its place (pushed on the
chat)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, open_chat, screen  # noqa: E402

META = {"id": "agent-control/deeplink", "title": "relay://go?to=settings&page=appearance opens Appearance",
        "spec": "docs/relay-agent-control.md", "flows": ["AC-NAV-F8"], "tags": ["agent-control", "navigation"]}


def run(q):
    q.seed("person_post", message="Ссылка: [Открыть оформление](relay://go?to=settings&page=appearance)")
    chat_list(q)
    open_chat(q, "Town Square")
    # The newest link (the bottom-most: the shared channel keeps earlier runs' links, one under the bar).
    # By its first word: OCR now and then drops a letter of «оформление» («офрмление», rc-3 otter2 runs).
    q.tap_text("Ссылка: Открыть", index=-1, below=q.screen_h * 0.5)
    # The push can take a moment on a busy simulator: ask the screen for up to 6 s.
    for _ in range(6):
        time.sleep(1.0)
        now = screen(q)
        if now.get("kind") == "settings":
            break
    expect(q, now.get("kind") == "settings" and now.get("page") == "appearance", "the link did not open Appearance: %s" % now)
    q.shot("deeplink-appearance")
