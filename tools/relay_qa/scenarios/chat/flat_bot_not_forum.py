"""A bot that answers flat is not shown as a forum, even if its DM once was one (QA chat bug 1).

Before: the dev bot's DM (made a forum by its app-task threads) opened a topic per message while the progress block
and the answer went to "New Chat". Now the DM is a plain chat once the bot has been seen answering flat.
"""
import contextlib
import os
import sys
import time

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


def forum_state(q):
    state = q.setup("bot-topics-state")
    data = state.get("extra") or state
    q.check("forums" in data, "the bot topic history can be checked")
    return data


@contextlib.contextmanager
def former_forum(q):
    """Recreate CHAT-003 even on a lane where no one ever used the bot's threads."""
    if not q.seeder or not q.seeder.cfg.get("scripted_dm"):
        yield
        return
    # These are live events. The launch screen may appear several seconds before the client
    # reconnects, and an exchange delivered only as history teaches no new reply style.
    q.seed("ui", action="ui_screen", args={}, timeout=10)
    state = forum_state(q)
    q.log("forum DMs before the scripted reply: %d" % len(state["forums"]))
    q.check(state.get("override") == "auto" and not state.get("bots"), "no forced forum settings on the QA lane")
    channel = q.seed("scripted_turn", threaded=True)["channel"]

    def is_forum():
        return any(c["channel"] == channel for c in forum_state(q)["forums"])

    try:
        deadline = time.monotonic() + 30
        while not is_forum():
            if time.monotonic() > deadline:
                q.fail("the threaded reply did not make this DM a forum")
            time.sleep(1)
        q.step("The former forum bot now replies directly in the chat")
        q.seed("scripted_turn", threaded=False)
        # AgentTurns learns a flat reply after 30 seconds of silence. A restart before that loses the turn.
        time.sleep(33)
        q.launch()
        yield
        q.check(not is_forum(), "the bot's flat answer cleared the previous forum")
    finally:
        if is_forum():
            # A broken build remembers the forum between launches. Clear that flag for this
            # scripted bot only, then leave its mode on the automatic setting we found.
            try:
                q.setup("bot-topics", bot="agent-browser", mode="off")
            finally:
                q.setup("bot-topics", bot="agent-browser", mode="auto")


def run(q):
    q.flow_begin("CHAT-TOPICS-1", "open the flat bot's DM")
    with former_forum(q):
        open_bot_dm(q)
        q.not_see(("New Chat", "Новый чат"), timeout=3)
        q.not_see(("New Thread", "Новая тема"), timeout=1)
        q.shot("plain-dm")
