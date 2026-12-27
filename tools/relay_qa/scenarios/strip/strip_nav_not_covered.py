"""STRIP-F5: nothing in a navigation bar is covered by the agent's state: titles, «Изм.»/Edit, the Hub hint, back
buttons with counters, compose, the browser's address field, on a phone and an iPad, working and needing the person.

Compares the indicator's frame with the frames of the bars' controls (accessibility tree) and of their text (OCR)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, nav_not_covered, open_bot_dm, seed  # noqa: E402

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "browser"))
from _common import open_browser  # noqa: E402

META = {
    "id": "strip/nav-not-covered",
    "title": "The agent's state covers nothing in the navigation bars (chat list, chat, browser; working and needs you)",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F5"],
    "tags": ["browser", "strip", "smoke", "ipad"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    # The Hub hint shows only while the person has a Hub card (no card: no hint, HubInlineTests). A lane whose user
    # has none (ac-1's agentctl, rc-2 QA) gets one for this check, removed afterwards.
    hub = q.seed("hub_list")
    seeded = False
    if not hub.get("slugs") or hub.get("muted"):
        if hub.get("muted"):
            q.seed("hub_mute", muted=False)
        # A stat card needs its fields since the server validates templates (rc-3: «the stat template needs fields»).
        q.seed("hub_post", slug="qa-strip-hint", title="Strip check", size="s", sizes=["s"], template="stat",
               fields={"value": "1", "caption": "QA"}, visual={"icon": "🧪"})
        seeded = True
    try:
        _run(q)
    finally:
        if seeded:
            q.seed("hub_remove", slug="qa-strip-hint")


def _run(q):
    chat_list(q)
    if not q.find(id="relay-hub-hint"):
        q.wait_for(id="relay-hub-hint", timeout=15)
    q.flow_begin("STRIP-F5", "every top bar, both states")
    for state in ("working", "needs"):
        seed(q, state)
        q.step("Chat list, %s" % state)
        nav_not_covered(q, texts=[(("Chats", "Чаты")), (("Edit", "Изм."))], ids=["relay-hub-hint"], what="chat list, " + state)
        q.shot("nav-chatlist-" + state)
    open_bot_dm(q)
    for state in ("working", "needs"):
        seed(q, state)
        q.step("The bot's chat, %s" % state)
        nav_not_covered(q, what="chat, " + state)
        q.shot("nav-chat-" + state)
    q.back()
    chat_list(q)
    open_browser(q)
    for state in ("working", "needs"):
        seed(q, state)
        q.step("Browser, %s" % state)
        nav_not_covered(q, ids=["relay-browser-address"], what="browser, " + state)
        q.shot("nav-browser-" + state)
