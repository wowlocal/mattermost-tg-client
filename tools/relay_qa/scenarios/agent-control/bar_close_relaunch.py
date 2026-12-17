"""Regression (AC-ANY-F3, «✕ on the bar → gone, and after relaunch»): the minimized bar's ✕ closes the agent, and it
stays closed after Relay is killed and launched again. Found 2026-12-15 on 8c72977c07: the bar is back after every
relaunch."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import bar_title, close_bar_if_any, expect, minimize_sheet, open_sheet, to_root  # noqa: E402

META = {
    "id": "agent-control/bar-close-relaunch",
    "title": "The minimized bar's ✕ sticks across a relaunch",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-ANY-F3"],
    "tags": ["agent-control", "sheet", "regression"],
    "bugs": ["AGEN-014"],
    "surfaces": ["relay-agent-sheet"],
    "run_on": {"size": ["default", "small", "large"]},   # Telegram's minimized bar is the phone's: in the iPad's split layout the sheet goes into the agent button (AGEN-017)
}


def run(q):
    to_root(q, "chats")
    close_bar_if_any(q)
    open_sheet(q)
    minimize_sheet(q)
    expect(q, bool(bar_title(q)), "the sheet did not minimize into the bar")
    q.shot("bar-up")
    q.step("✕ on Telegram's minimized bar")
    q.tap_xy(28, q.screen_h - 50, "the minimized bar's ✕ (Telegram's bar, unlabelled in the tree)")
    time.sleep(1.5)
    expect(q, not bar_title(q), "✕ did not close the bar")
    q.shot("bar-closed")
    q.launch()
    time.sleep(5)
    q.shot("after-relaunch")
    expect(q, not bar_title(q), "the closed agent bar is back after a relaunch")
