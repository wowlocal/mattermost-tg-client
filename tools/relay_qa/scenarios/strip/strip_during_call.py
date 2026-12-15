"""STRIP-F6: during a call the call keeps Telegram's bar; the agent's strip is the thin row under it, still tappable,
and covers nothing; when the call ends the strip goes back up into the bar.

The call's bar is the debug remote's fake one (`agent-browser do=fake-call`), put on the bar exactly as
SharedAccountContext puts a real call's (setForceInCallStatusBar); placing a LiveKit call per run is not cheap on a
simulator (docs/relay-agent-status-strip.md, «Not tapped, because»)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, nav_not_covered, open_bot_dm, seed, strip  # noqa: E402

META = {
    "id": "strip/during-call",
    "title": "During a call: the call's bar on top, the agent's row under it, a tap on the row opens the task list",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F6"],
    "tags": ["browser", "strip"],
    "surfaces": ["relay-agent-status-bar"],
}


def call_bar(q):
    found = q.wait_for(id="relay-debug-fake-call-bar", timeout=6)
    q.check(bool(found), "the call's bar is up")
    return found[0]


def run(q):
    chat_list(q)
    seed(q, "working", count=2)
    alone = strip(q)
    q.flow_begin("STRIP-F6", "a call starts while the agent works")
    q.setup("agent-browser", do="fake-call", on="1")
    time.sleep(1.5)
    call = call_bar(q)
    row = strip(q)
    q.check(call.y <= 1, "the call's bar is the status bar's (top %d)" % call.y)
    q.check(abs(row.y - (call.y + call.h)) <= 2, "the agent's row hangs right under the call's bar: call %r, row %r" % (call, row))
    q.check(row.label == alone.label, "the row says what the strip said: %r" % row.label)
    q.check(36 <= row.h <= 44, "the row is Telegram's panel height (%d)" % row.h)
    nav_not_covered(q, texts=[("Chats", "Чаты")], what="chat list during a call")
    q.shot("strip-call-chatlist")
    open_bot_dm(q)
    strip(q)
    nav_not_covered(q, what="chat during a call")
    q.shot("strip-call-chat")
    q.step("Tap the agent's row: the task list opens (not the call)")
    q.tap(id="relay-agent-status-bar")
    q.see(id="relay-tab-overview", timeout=8)
    q.tap(id="relay-tab-overview-done")
    q.not_see(id="relay-tab-overview", timeout=4)
    q.step("The call ends: its bar leaves and the strip goes back up into the status bar")
    q.setup("agent-browser", do="fake-call", on="0")
    time.sleep(2.0)
    q.not_see(id="relay-debug-fake-call-bar", timeout=3)
    back = strip(q)
    q.check(back.y <= 1, "the strip is the status bar's again (top %d)" % back.y)
    q.not_see(id="relay-island", timeout=1)
    q.shot("strip-after-call-chat")
