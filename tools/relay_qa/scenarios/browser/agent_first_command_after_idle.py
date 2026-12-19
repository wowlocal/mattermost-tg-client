"""PERF-002's guard: the agent's page is parked (its stage at alpha 0) from 2 s after the last command; the first command
after a longer pause wakes it (one frame and `visibilityState` visible, at most 500 ms) and must succeed: a snapshot, and
after another pause a screenshot. The waits are in the debug state (`stageWakes`), so a device run shows whether WebKit
throttled the parked page (docs/relay-agent-offscreen.md)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import ALLOW, alert_gone, ask, expect_outcome, open_bot_dm, reset, see_alert, tap_button  # noqa: E402

META = {
    "id": "browser/agent-first-command-after-idle",
    "title": "The first agent command after a pause (the page parked) wakes the page and succeeds",
    "spec": "docs/relay-agent-offscreen.md",
    "flows": ["PERF-002"],
    "tags": ["browser", "agent"],
}

TASK = "idle-wake"


def state(q):
    return q.setup("agent-browser", do="state").get("extra") or {}


def after_pause(q, action, wakes_before):
    q.step("Idle 4 s (the stage parks after 2 s), then the bot's %s" % action)
    time.sleep(4.0)
    s = state(q)
    staged = s.get("offscreen") and s.get("stage") == "offscreen"
    if staged:
        q.check(s.get("stageParked") is True, "the stage is parked after the pause (%s)" % s.get("stageParked"))
    cid = ask(q, url=None, action=action, task=TASK)
    expect_outcome(q, cid, "ok")
    s = state(q)
    wakes = s.get("stageWakes") or []
    q.log("stageWakes %s" % wakes[-3:])
    if staged:
        q.check(len(wakes) > wakes_before and wakes[-1].get("action") == action,
                "the %s waited for its parked page to wake (%s)" % (action, wakes[-1:] or "none"))
        q.check((wakes[-1].get("ms") or 0) <= 500, "the wake wait is capped at 500 ms (%s ms)" % wakes[-1].get("ms"))
    return len(wakes)


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("PERF-002", "the bot opens a page, pauses, then acts on it")
    cid = ask(q, task=TASK)
    see_alert(q)
    tap_button(q, ALLOW)
    alert_gone(q)
    expect_outcome(q, cid, "ok")
    first = state(q)
    q.log("after open: offscreen=%s stage=%s parked=%s" % (first.get("offscreen"), first.get("stage"), first.get("stageParked")))
    n = len(first.get("stageWakes") or [])
    n = after_pause(q, "snapshot", n)
    after_pause(q, "screenshot", n)
    q.shot("after-idle-commands")
    close = ask(q, url=None, action="close", task=TASK)
    expect_outcome(q, close, "ok")
    reset(q)
