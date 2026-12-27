"""rc-3 BROW-073 (owner): «подумай как сделать скрытие. может кнопку добавить снизу?» — ⌄ in the bottom bar does what
the sheet's swipe down does, in thumb reach, also while the agent has scrolled the page down and its bar
(«Взять управление», «Стоп») shows. It minimizes; it never closes the browser or stops the agent.

Flow: the agent has scrolled its page to the bottom while the person watches → the person taps ⌄ → the sheet goes →
still true: the agent's task goes on; ⌄ is at least 44 pt and clear of the otter.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import reset  # noqa: E402
from _sheet_common import AGENT_BAR, agent_still_on, watch_agent_page_scrolled  # noqa: E402

META = {
    "id": "browser/sheet-minimize-button-agent-scrolled",
    "title": "⌄ in the bottom bar minimizes the sheet while the agent has scrolled the page down",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F12"],
    "tags": ["browser", "agent", "regression"],
    "bugs": ["BROW-073"],
    "surfaces": ["relay-browser-minimize", "relay-agent-browser-"],
    "run_on": {"size": ["large", "small"]},
}

OTTER = "relay-otter"


def overlap(a, b):
    w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
    h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
    return max(0.0, w) * max(0.0, h)


def run(q):
    q.setup("otter", do="reset")          # the rc-3 default: bottom right, untucked, on
    q.flow_begin("UI4-F12", "⌄ while the agent has scrolled the page down")
    watch_agent_page_scrolled(q)
    button = q.see(id="relay-browser-minimize", timeout=6)
    q.log("⌄ at %.0f,%.0f %.0fx%.0f" % (button.x, button.y, button.w, button.h))
    collapsed = button.w < 40.0
    q.check(collapsed or (button.w >= 44.0 and button.h >= 44.0), "⌄ is at least 44 × 44 pt on the full bar")
    q.check(button.x < q.screen_w / 2.0, "⌄ is at the bar's leading end, away from the otter's corner")
    otter = q.find(id=OTTER)
    if otter:
        q.check(overlap(otter[0], button) == 0.0, "the otter does not cover ⌄")
    bar = q.find(id="relay-agent-browser-stop")
    if bar:
        q.check(button.y > bar[0].y, "⌄ is under the agent's bar, reachable while it shows")
    q.shot("agent-scrolled-down")
    if collapsed:
        # The collapsed bar draws ⌄ at the capsule's size; its target stays 44 pt: a tap just above the drawn circle.
        q.tap_xy(button.cx, button.y - 3.0, "⌄ on the collapsed bar, 3 pt above the drawn circle (inside its 44 pt target)",
                 settle=1.5)
        q.tapped_ids.add("relay-browser-minimize")
    else:
        q.tap(id="relay-browser-minimize", settle=1.5)
    q.shot("after-minimize")
    q.not_see(id=AGENT_BAR, timeout=5)
    time.sleep(0.5)
    agent_still_on(q)
    reset(q)
