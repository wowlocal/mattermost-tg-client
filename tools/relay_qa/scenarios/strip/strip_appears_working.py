"""STRIP-F1: while an agent works, Telegram's call-bar strip says so above the navigation bars, which move down."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import WORKING_TITLE, chat_list, nav_not_covered, open_bot_dm, seed, strip  # noqa: E402

META = {
    "id": "strip/appears-working",
    "title": "The strip shows while the agent works, on the chat list and in a chat",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F1"],
    "tags": ["browser", "strip", "smoke"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    chat_list(q)
    title_before = q.see(("Chats", "Чаты"), ocr="only", exact=True)
    q.flow_begin("STRIP-F1", "an agent works")
    seed(q, "working")
    bar = strip(q)
    q.check(bar.y <= 1, "the strip is the status bar's (top %d)" % bar.y)
    q.check(q.L("Agent working", "Агент работает") in bar.label and WORKING_TITLE in bar.label,
            "the strip reads «%s · %s»: %r" % (q.L("Agent working", "Агент работает"), WORKING_TITLE, bar.label))
    q.check(getattr(bar, "value", "") == "working", "the strip's state is working (%r)" % getattr(bar, "value", ""))
    title_after = q.see(("Chats", "Чаты"), ocr="only", exact=True)
    q.check(title_after.y >= bar.y + bar.h - 2, "«Чаты» moved below the strip (%d -> %d, strip bottom %d)" % (
        title_before.y, title_after.y, bar.y + bar.h))
    nav_not_covered(q, what="chat list")
    q.shot("strip-working-chatlist")
    open_bot_dm(q)
    strip(q)
    nav_not_covered(q, what="the bot's chat")
    q.shot("strip-working-chat")
