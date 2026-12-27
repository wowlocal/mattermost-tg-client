"""OTTE-013 (QA on the real dev bot): a Hermes turn answers and then keeps working a little (a progress post after the
answer), so the otter went thinking → speaking → thinking → idle and never showed «done». The turn's end is its ✓:
«done» once, when the work after the answer is over, then idle. The bot's side is seeded as Hermes posts on Mattermost
(SEED: a progress post, the answer, another progress post); the person looks at the chat list."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import OTTER, expect, otter, reset, tab, to_root, wait_mood  # noqa: E402

META = {"id": "otter/moods-turn-done", "title": "A turn that works on after its answer still ends with «done»",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F11"], "tags": ["otter", "regression"], "bugs": ["OTTE-013"],
        "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    tab(q, "Chats", "Чаты")
    otter(q)
    q.flow_begin("OTTER-F11", "progress → answer → progress again → done → idle")
    q.seed("bot_post", message="📖 client_browser_page_text...")
    expect(q, wait_mood(q, "thinking", timeout=5), "the otter is not thinking during the agent's progress")
    time.sleep(1.0)
    q.seed("bot_post", message="На странице 38 товаров.")
    time.sleep(0.8)
    q.seed("bot_post", message="💻 terminal\n```\nls\n```")
    seen, deadline = [], time.time() + 16
    while time.time() < deadline:
        o = q.find(id=OTTER)
        mood = ((o[0].value or "") if o else "(none)").split(" ")[0]
        if not seen or seen[-1][1] != mood:
            seen.append((round(time.time() - deadline + 16, 1), mood))
            if mood == "done":
                q.shot("turn-done")
        time.sleep(0.3)
    q.log("moods after the answer: %s" % ", ".join("%s@%.1fs" % (m, t) for t, m in seen))
    moods = [m for _, m in seen]
    expect(q, "done" in moods, "the turn ended without «done»: %s" % " → ".join(moods))
    expect(q, moods[-1] == "idle", "the otter did not settle back to idle (%s)" % moods[-1])
