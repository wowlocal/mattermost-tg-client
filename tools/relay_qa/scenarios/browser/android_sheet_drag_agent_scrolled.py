"""Android, rc-3 BROW-073 (owner): «проблема с браузером в шторке. сложно смахнуть, особенно когда агент управляет
страницей и скроллит где-то вниз». Telegram Android pulls the browser sheet down only by over-pulling a page that is at
its top; its header (WebActionBar) takes no drag at all, so with the page scrolled down (the agent's scroll) the sheet
could not be pulled down anywhere. Telegram's browser is dragged by its header at any scroll position.

Flow: the agent has scrolled its page to the bottom while the person watches → the person drags the header down → the
sheet goes (the agent's page back offscreen) → still true: the agent's task goes on.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_sheet_common import BAR, HEADER, agent_still_on, end_task, watch_agent_page_scrolled  # noqa: E402

META = {
    "id": "browser/android-sheet-drag-agent-scrolled",
    "title": "Android: the sheet comes down by its header while the agent has scrolled the page down",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F11"],
    "tags": ["android", "browser", "agent", "regression"],
    "bugs": ["BROW-073"],
    "platforms": ["android"],
}


def run(q):
    q.flow_begin("UI4-F11", "drag the header down while the agent has scrolled the page down")
    watch_agent_page_scrolled(q)
    q.shot("agent-scrolled-down")
    x, y = HEADER
    q.drag(x, y, x, y + 440.0, "the browser's header, dragged down as Telegram's", duration=0.6, settle=1.5)
    q.shot("after-drag")
    q.not_see(BAR, ocr=False, timeout=5)
    agent_still_on(q)
    end_task(q)
