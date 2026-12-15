"""BROW-024: the compact island covered the chat list's «Чаты» and a chat's title. With an agent working, the chat
list's title and Hub hint and the chat's name stay clear of the agent's state."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, nav_not_covered, open_bot_dm, seed  # noqa: E402

META = {
    "id": "strip/regress-brow024-titles",
    "title": "Working: «Чаты» and the chat's name are not covered",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F5"],
    "tags": ["browser", "strip", "regression"],
    "bugs": ["BROW-024"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    # The chat first, by a real tap, then back: the check runs after real input (the gate counts a red run only then).
    chat_list(q)
    seed(q, "working")
    open_bot_dm(q)
    nav_not_covered(q, texts=["Agent Browser"], what="chat")
    q.shot("brow024-chat")
    q.back()
    chat_list(q)
    nav_not_covered(q, texts=[("Chats", "Чаты")], what="chat list")
    q.shot("brow024-chatlist")
