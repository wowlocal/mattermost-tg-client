"""rc-3 BROW-073 (owner): «проблема с браузером в шторке. сложно смахнуть, особенно когда агент управляет страницей и
скроллит где-то вниз». Relay's bottom chrome left the sheet no header: the page reached the card's top edge, so a drag
there scrolled the page and the sheet came down only with the page at its top. Telegram's browser is dragged by its
header at any scroll position.

Flow: the agent has scrolled its page to the bottom while the person watches → the person drags the sheet down by its
top → the sheet goes (the agent's page back offscreen) → still true: the agent's task goes on.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import reset  # noqa: E402
from _sheet_common import AGENT_BAR, agent_still_on, sheet_top, watch_agent_page_scrolled  # noqa: E402

META = {
    "id": "browser/sheet-drag-agent-scrolled",
    "title": "The sheet comes down by its top while the agent has scrolled the page down",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F11"],
    "tags": ["browser", "agent", "regression"],
    "bugs": ["BROW-073"],
    "surfaces": ["relay-browser-grabber", "relay-agent-browser-"],
    "run_on": {"size": ["large", "small"]},
}


def run(q):
    q.flow_begin("UI4-F11", "drag the sheet down by its top while the agent has scrolled the page down")
    watch_agent_page_scrolled(q)
    q.shot("agent-scrolled-down")
    x, y = sheet_top(q)
    q.drag(x, y, x, y + 460.0, "the sheet's top, dragged down as Telegram's browser header", duration=0.5, settle=1.5)
    q.tapped_ids.add("relay-browser-grabber")
    q.shot("after-drag")
    q.not_see(id=AGENT_BAR, timeout=5)
    time.sleep(0.5)
    agent_still_on(q)
    reset(q)
