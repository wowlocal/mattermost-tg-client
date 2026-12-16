"""OTTER-F11: the agent's reply: while the bot types → `thinking`; while its answer streams in (posted, then edited) →
`speaking`; after it → `done`, then `idle`. The bot's side is the dev bot (SEED: typing, a post, edits), as Hermes
does on Mattermost; the person looks at the chat list."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import tab, OTTER, expect, otter, reset, to_root, wait_mood  # noqa: E402

META = {"id": "otter/moods-reply", "title": "The otter thinks while the agent types and speaks while its answer streams",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F11"], "tags": ["otter"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    # The person looks at the chat list (a real tap on its tab: they are there, nothing else is touched).
    tab(q, "Chats", "Чаты")
    otter(q)
    q.flow_begin("OTTER-F11", "typing → streaming answer → done → idle")
    q.seed("bot_typing")
    expect(q, wait_mood(q, "thinking", timeout=5), "the otter is not thinking while the agent types")
    q.shot("reply-thinking")
    post = q.seed("bot_post", message="Смотрю…")
    text = "Смотрю"
    seen = False
    for i in range(6):
        text += " и ещё немного"
        q.seed("bot_edit", id=post["id"], message=text)
        o = q.find(id=OTTER)
        if o and (o[0].value or "").startswith("speaking"):
            seen = True
            if i == 2:
                q.shot("reply-speaking")
        time.sleep(0.7)
    expect(q, seen or wait_mood(q, "speaking", timeout=1), "the otter never spoke while the answer streamed")
    expect(q, wait_mood(q, "done", timeout=6), "no «done» after the answer")
    expect(q, wait_mood(q, "idle", timeout=8), "the otter did not settle back to idle")
