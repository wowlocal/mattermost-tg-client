"""STRIP-F2: when the agent needs the person, the strip turns orange and says «Нужны вы · …»."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import NEEDS_TITLE, chat_list, nav_not_covered, open_bot_dm, seed, strip  # noqa: E402

META = {
    "id": "strip/needs-you",
    "title": "The strip turns to «Нужны вы» when the agent needs the person",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F2"],
    "tags": ["browser", "strip"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    chat_list(q)
    open_bot_dm(q)
    seed(q, "working")
    before = strip(q)
    q.flow_begin("STRIP-F2", "the agent needs the person")
    seed(q, "needs")
    bar = strip(q)
    q.check(getattr(bar, "value", "") == "needsYou", "the strip's state is needsYou (%r)" % getattr(bar, "value", ""))
    q.check(bar.label.startswith(q.L("Needs you", "Нужны вы")) and NEEDS_TITLE in bar.label,
            "the strip reads «%s · %s»: %r" % (q.L("Needs you", "Нужны вы"), NEEDS_TITLE, bar.label))
    q.check(abs(bar.h - before.h) <= 1 and bar.y == before.y, "the strip keeps its place and height (nothing jumps): %r -> %r" % (before, bar))
    q.see(q.L("Needs you", "Нужны вы"), ocr="only", timeout=4)
    nav_not_covered(q, what="the bot's chat, needs you")
    q.shot("strip-needs-chat")
