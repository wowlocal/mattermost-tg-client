"""Shared steps for the browser sheet's minimize (rc-3 BROW-073). Files starting with _ are not scenarios.

The bot's side is the dev bot's browser commands through the plugin (`q.seed("agent_command", …)`, SEED: the bot's
turn): it opens the long fixture page as a task, and once the person watches it, scrolls it to the bottom. The person's
side is real input: Telegram's permission alert, «Смотреть» on the start page, then the action under test.
"""
import time

from _common import open_browser
from _consent_common import ALLOW, TITLE, ask, expect_outcome, reset

TASK = "qa-sheet-drag"
# The long fixture's first and last articles (http://127.0.0.1:8895/long.html).
FIRST = ("Статья 1", "Статья 1")
AGENT_BAR = "relay-agent-browser-bar"


def follow_system_theme(q):
    """The app's theme follows the simulator's appearance (the matrix's light/dark variants), set through agent control
    (SEED: Settings ▸ Appearance ▸ Auto-Night «Как в системе»), once per lane."""
    view = q.seed("ui", action="ui_settings_get", args={"ids": ["appearance.auto_night"]}, timeout=25)
    if "system" in str(view.get("result")):
        return
    q.seed("ui", action="ui_settings_set", args={"id": "appearance.auto_night", "value": "system"}, timeout=25)
    time.sleep(4.0)                       # the agent-control toast goes


def watch_agent_page_scrolled(q):
    """The person watches the agent's page and the agent has scrolled it to the bottom. Returns the agent's task."""
    reset(q)                              # the bot is not allowed yet and has no task (SETUP)
    follow_system_theme(q)
    open_browser(q)
    ask(q, timeout_ms=120000, action="open", task=TASK, title="QA")
    if q.wait_for(TITLE, ocr="only", timeout=30):
        time.sleep(0.8)
        q.tap_text(ALLOW, exact=True)
    q.wait_for(id="relay-start-task-open-", timeout=20)
    watch = [e for e in q.screen() if (e.id or "").startswith("relay-start-task-open-")]
    q.check(bool(watch), "the start page offers «Смотреть» for the agent's page")
    q.tap_xy(watch[0].cx, watch[0].cy, "«Смотреть» (the agent's page)")
    q.tapped_ids.add(watch[0].id)
    q.see(id=AGENT_BAR, timeout=15)
    q.see(FIRST, ocr="only", exact=True, timeout=10)
    q.step("The agent scrolls its page to the bottom (the bot's turn)")
    out = q.seed("agent_command", action="scroll", args={"direction": "bottom"}, task=TASK, title="QA", timeout_ms=60000)
    expect_outcome(q, out["id"], "ok", wait=30)
    time.sleep(1.0)
    q.not_see(FIRST, ocr="only", exact=True, timeout=4)
    q.see(id=AGENT_BAR, timeout=4)


def sheet_top(q):
    """Where a person grabs the sheet: Relay's strip at its top (`relay-browser-grabber`), else (builds before
    BROW-073) the sheet's top edge, 12 pt into the card under the status bar."""
    grabber = q.find(id="relay-browser-grabber")
    if grabber:
        g = grabber[0]
        return g.cx, g.cy
    app = next((e for e in q.screen() if e.type == "Application"), None)
    top = 0.0
    for e in q.screen():
        # The status bar's height: the card starts 10 pt under it (Telegram's modal container).
        if e.type == "StatusBar" or (e.id or "") == "StatusBar":
            top = max(top, e.y + e.h)
    top = top or 54.0
    return (app.w / 2.0 if app else q.screen_w / 2.0), top + 10.0 + 12.0


def agent_still_on(q):
    """Still true: the agent's task goes on after the minimize (a command of the bot's answers), and the start page
    offers its page again."""
    q.step("The agent's next command still runs (the bot's turn)")
    out = q.seed("agent_command", action="status", task=TASK, title="QA", timeout_ms=60000)
    expect_outcome(q, out["id"], "ok", wait=30)
    q.wait_for(id="relay-start-task-open-", timeout=10)
    watch = [e for e in q.screen() if (e.id or "").startswith("relay-start-task-open-")]
    q.check(bool(watch), "the agent's page is still listed («Смотреть»): its session goes on")
