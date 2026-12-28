"""STRIP-F3: a tap on the strip opens the agent's task (several tasks, or one without a page here: the task list)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, seed, strip, tap_strip  # noqa: E402

META = {
    "start_at_chats": True,
    "id": "strip/tap-opens-task",
    "title": "A tap on the strip opens the task list; closing it leaves the strip as it was",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F3"],
    "tags": ["browser", "strip", "smoke", "ipad"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    chat_list(q)
    seed(q, "working", count=2)
    before = strip(q)
    q.flow_begin("STRIP-F3", "tap the strip")
    tap_strip(q, before)
    q.see(id="relay-tab-overview", timeout=8)
    q.shot("strip-tap-overview")
    q.step("Close the overview: the strip is still there, unchanged")
    q.tap(id="relay-tab-overview-done")
    q.not_see(id="relay-tab-overview", timeout=4)
    after = strip(q)
    q.check(after.label == before.label, "the strip says the same: %r" % after.label)
    q.see(("Chats", "Чаты"), ocr="only", exact=True)
