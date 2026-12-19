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


def after_pause(q, action):
    q.step("Idle 4 s (the stage parks after 2 s), then the bot's %s" % action)
    time.sleep(4.0)
    s = state(q)
    q.check(s.get("offscreen") and s.get("stage") == "offscreen",
            "the agent's page is on the offscreen stage (offscreen=%s stage=%s)" % (s.get("offscreen"), s.get("stage")))
    q.check(s.get("stageParked") is True, "the stage is parked after the pause (%s)" % s.get("stageParked"))
    cid = ask(q, url=None, action=action, task=TASK)
    expect_outcome(q, cid, "ok")
    wakes = [w for w in (state(q).get("stageWakes") or []) if w.get("id") == cid]
    q.log("stageWake %s" % wakes)
    q.check(len(wakes) == 1, "the %s waited for its parked page to wake (%s)" % (action, wakes or "none"))
    if wakes:
        # The page answers at 500 ms, the native watchdog 150 ms later; scheduling adds a little.
        q.check((wakes[0].get("ms") or 0) < 900, "the wake wait is capped (%s ms)" % wakes[0].get("ms"))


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
    after_pause(q, "snapshot")
    after_pause(q, "screenshot")
    q.shot("after-idle-commands")
    close = ask(q, url=None, action="close", task=TASK)
    expect_outcome(q, close, "ok")
    reset(q)
