"""Android, rc-3 BROW-073 (owner): «подумай как сделать скрытие. может кнопку добавить снизу?» — ⌄ in the agent's dock
under the page does what the sheet's swipe down does, in thumb reach, also while the agent has scrolled the page down.
It minimizes; it never closes the browser or stops the agent.

Flow: the agent has scrolled its page to the bottom while the person watches → the person taps ⌄ → the sheet goes →
still true: the agent's task goes on; ⌄ is at least 48 dp, at the dock's leading end and clear of the otter.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_sheet_common import BAR, agent_still_on, end_task, watch_agent_page_scrolled  # noqa: E402

META = {
    "id": "browser/android-sheet-minimize-agent-scrolled",
    "title": "Android: ⌄ in the agent's dock minimizes the sheet while the agent has scrolled the page down",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F12"],
    "tags": ["android", "browser", "agent", "regression"],
    "bugs": ["BROW-073"],
    "surfaces": ["relay-browser-minimize"],
    "platforms": ["android"],
}

OTTER = "relay-otter"


def overlap(a, b):
    w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
    h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
    return max(0.0, w) * max(0.0, h)


def run(q):
    q.flow_begin("UI4-F12", "⌄ while the agent has scrolled the page down")
    watch_agent_page_scrolled(q)
    button = q.see(id="relay-browser-minimize", timeout=6)
    q.log("⌄ at %.0f,%.0f %.0fx%.0f" % (button.x, button.y, button.w, button.h))
    q.check(button.w >= 47.0 and button.h >= 47.0, "⌄ is at least 48 × 48 dp")
    q.check(button.x + button.w / 2.0 < q.screen_w / 2.0, "⌄ is at the dock's leading end, away from the otter's corner")
    q.check(button.label in ("Minimize", "Свернуть"), "⌄ reads «Свернуть» / Minimize: %r" % button.label)
    otter = q.find(id=OTTER)
    if otter:
        q.check(overlap(otter[0], button) == 0.0, "the otter does not cover ⌄")
    bar = q.find(BAR)
    if bar:
        q.check(button.y >= bar[0].y - 8.0, "⌄ is in the agent's dock under the page")
    q.shot("agent-scrolled-down")
    q.tap(id="relay-browser-minimize", settle=1.5)
    q.shot("after-minimize")
    q.not_see(BAR, ocr=False, timeout=5)
    agent_still_on(q)
    end_task(q)
