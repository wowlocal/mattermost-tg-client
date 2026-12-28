"""BROW-053: the compact island hid «Чаты» (invisible in dark) and the chat's name; the expanded one cut «Изм.» to
«Изм» and the back button's «428» to «42». Needs you: «Изм.» whole on the chat list; in a chat, the back button's
counter and the name whole."""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, indicator, nav_not_covered, open_bot_dm, seed  # noqa: E402

META = {
    "id": "strip/regress-brow053-edit-counter",
    "title": "Needs you: «Изм.»/Edit, the back button's counter and the titles are whole",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F5"],
    "tags": ["browser", "strip", "regression", "ipad"],
    "bugs": ["BROW-053"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    chat_list(q)
    seed(q, "needs")
    nav_not_covered(q, texts=[("Chats", "Чаты"), ("Edit", "Изм.")], what="chat list, needs you")
    q.shot("brow053-chatlist-needs")
    open_bot_dm(q)
    seed(q, "needs")
    ind = nav_not_covered(q, texts=["Agent Browser"], what="chat, needs you")
    # The back button's counter (the unread count beside «‹»), read off the screen in the bar's band, must not touch
    # the indicator.
    counters = [t for t in q.d.texts() if re.fullmatch(r"\d{1,5}", t.label.strip()) and t.y < ind.y + ind.h + 90]
    for t in counters:
        q.check(not (t.x < ind.x + ind.w and ind.x < t.x + t.w and t.y < ind.y + ind.h and ind.y < t.y + t.h),
                "the back counter «%s» %r is clear of the indicator %r" % (t.label, t, ind))
    q.shot("brow053-chat-needs")
    indicator(q)
