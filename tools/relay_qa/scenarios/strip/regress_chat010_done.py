"""CHAT-010: the island kept the last step's icon after the agent was done and covered navigation titles. Done: the
strip says ✓ (no ⌨️) without covering the chat's name, then leaves."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, nav_not_covered, open_bot_dm, seed  # noqa: E402

META = {
    "id": "strip/regress-chat010-done",
    "title": "Done: ✓, nothing covered, then the agent's state leaves",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F4"],
    "tags": ["browser", "strip", "regression"],
    "bugs": ["CHAT-010"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    chat_list(q)
    open_bot_dm(q)
    seed(q, "working")
    q.setup("agent-browser", do="island-demo", state="done")
    time.sleep(0.8)
    ind = nav_not_covered(q, texts=["Agent Browser"], what="chat, done")
    q.check("⌨" not in ind.label and "✓" in ind.label, "the agent's state says ✓, not the last step: %r" % ind.label)
    q.shot("chat010-done")
    q.not_see(id="relay-agent-status-bar", timeout=7)
    q.not_see(id="relay-island", timeout=1)
