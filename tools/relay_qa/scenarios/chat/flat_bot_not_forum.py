"""A bot that answers flat is not shown as a forum, even if its DM once was one (QA chat bug 1).

Before: the dev bot's DM (made a forum by its app-task threads) opened a topic per message while the progress block
and the answer went to "New Chat". Now the DM is a plain chat once the bot has been seen answering flat.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import open_bot_dm  # noqa: E402

META = {
    "id": "chat/flat-bot-not-forum",
    "title": "A flat-answering bot's DM has no topic bar",
    "spec": "docs/relay-bot-topics.md",
    "flows": ["CHAT-TOPICS-1"],
    "tags": ["chat", "regression", "real-bot"],
    "bugs": ["CHAT-003"],
}


def run(q):
    q.flow_begin("CHAT-TOPICS-1", "open the flat bot's DM")
    open_bot_dm(q)
    q.not_see(("New Chat", "Новый чат"), timeout=3)
    q.not_see(("New Thread", "Новая тема"), timeout=1)
    q.shot("plain-dm")
