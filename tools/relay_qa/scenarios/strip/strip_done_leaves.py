"""STRIP-F4: when the agent is done the strip says «✓ Готово · …», then leaves as the call bar does; the bars move back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import BOT, WORKING_TITLE, chat_list, open_bot_dm, seed, strip  # noqa: E402

META = {
    "id": "strip/done-leaves",
    "title": "Done: ✓ in the strip, then it leaves and the navigation bar comes back up",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F4"],
    "tags": ["browser", "strip"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    chat_list(q)
    open_bot_dm(q)
    title = q.see(BOT, ocr="only", exact=True, above=180)
    seed(q, "working")
    strip(q)
    q.flow_begin("STRIP-F4", "the agent is done")
    q.setup("agent-browser", do="island-demo", state="done")
    time.sleep(0.8)
    bar = strip(q)
    q.check(bar.label.startswith("✓ ") and q.L("Done", "Готово") in bar.label and WORKING_TITLE in bar.label,
            "the strip reads «✓ %s · %s»: %r" % (q.L("Done", "Готово"), WORKING_TITLE, bar.label))
    q.check("⌨" not in bar.label, "no step icon left after done: %r" % bar.label)
    # Reading the strip takes seconds on a slow lane and «✓» stays only a few: shown again for its picture.
    q.setup("agent-browser", do="island-demo", state="working")
    time.sleep(0.8)
    q.setup("agent-browser", do="island-demo", state="done")
    time.sleep(0.6)
    q.shot("strip-done-chat")
    q.step("A few seconds later the strip has gone")
    q.not_see(id="relay-agent-status-bar", timeout=7)
    q.not_see(id="relay-island", timeout=1)
    time.sleep(0.6)
    still = q.see(BOT, ocr="only", exact=True, above=180)
    q.check(abs(still.y - title.y) <= 3, "the chat's title is back where it was (%d -> %d)" % (title.y, still.y))
    q.shot("strip-gone-chat")
