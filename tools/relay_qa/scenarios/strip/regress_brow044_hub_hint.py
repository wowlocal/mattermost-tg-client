"""BROW-044: on phones the compact island sat on «Chats» and half of the Hub hint button, and on a chat's name. The
Hub hint and the title stay clear (and the hint still opens the band... not part of this bug)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, nav_not_covered, open_bot_dm, seed  # noqa: E402

META = {
    "id": "strip/regress-brow044-hub-hint",
    "title": "Working, light/EN: the Hub hint and «Chats» are not covered; nor the chat's name",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F5"],
    "tags": ["browser", "strip", "regression"],
    "bugs": ["BROW-044"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    # The chat first, by a real tap, then back: the check runs after real input (the gate counts a red run only then).
    # The Hub hint shows only while the person has a Hub card (no card, no hint: RelayHubPanel.hasCards); one card first.
    q.seed("hub_post", slug="qa-a", title="QA Alpha", size="s", sizes=["s"], fields={"value": "QA-A"},
           visual={"icon": "🧪"})
    q.seed("wait", seconds=1.5)
    chat_list(q)
    seed(q, "working")
    open_bot_dm(q)
    nav_not_covered(q, texts=["Agent Browser"], what="chat")
    q.shot("brow044-chat")
    q.back()
    chat_list(q)
    nav_not_covered(q, texts=[("Chats", "Чаты")], ids=["relay-hub-hint"], what="chat list")
    q.shot("brow044-chatlist")
