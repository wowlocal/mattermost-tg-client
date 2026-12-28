"""BROW-045 (iPad): the island covered the browser's address field (working), the chat list's compose button and the
open chat's ✕ and title (needs you). On a phone the same checks hold for its single column."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, nav_not_covered, open_bot_dm, seed  # noqa: E402

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "browser"))
from _common import open_browser  # noqa: E402

META = {
    "id": "strip/regress-brow045-ipad-bars",
    "title": "iPad: the address field (working) and the split view's bars (needs you) are not covered",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F5"],
    "tags": ["browser", "strip", "regression", "ipad"],
    "bugs": ["BROW-045"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    chat_list(q)
    open_bot_dm(q)
    seed(q, "needs")
    nav_not_covered(q, texts=["Agent Browser"], what="chat, needs you")
    q.shot("brow045-chat-needs")
    q.back()
    chat_list(q)
    open_browser(q)
    seed(q, "working")
    nav_not_covered(q, ids=["relay-browser-address"], what="browser, working")
    q.shot("brow045-browser")
