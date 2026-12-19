"""Android: shared steps for the browser sheet's minimize (rc-3 BROW-073). Files starting with _ are not scenarios.

The bot's side is the dev bot's browser commands through the plugin (`q.seed("agent_command", …)`, SEED: the bot's
turn): it opens the long fixture page as a task (offscreen), and once the person watches it, scrolls it to the bottom.
The person's side is real input: Telegram's permission alert (the first time), the floating pill that watches the
agent's page, then the action under test. Android's browser keeps Telegram's header (WebActionBar: ✕, the title, ⌄,
⋮); the agent's dock (`relay-agent-browser-bar`) sits under the page.
"""
import time

TASK = "qa-sheet-drag-android"
TITLE = "QA"
URL = "http://127.0.0.1:8895/long.html"
FIRST = "Статья 1"                       # the long fixture's first article (its text is Russian in both languages)
BAR = "relay-agent-browser-bar"          # the dock's panel (content description)
ALLOW = ("Allow", "Разрешить")
# The floating pill of the agent's offscreen page (OCR reads its middle dot as a bullet now and then).
PILL = ("Agent Browser · " + TITLE, "Agent Browser • " + TITLE)
HEADER = (205.0, 79.0)                   # the browser's title in Telegram's WebActionBar (dp; it has no identifier)


def bot(q, action, wait=30, **kw):
    """The bot's command (SEED) and its outcome: "ok", an error code or "pending"."""
    out = q.seed("agent_command", action=action, task=TASK, title=TITLE, timeout_ms=60000, **kw)
    view = q.seed("agent_result", id=out["id"], wait=wait)
    if view.get("pending"):
        return "pending"
    if view.get("state") == "done":
        result = view.get("result") or {}
        return "ok" if result.get("ok") else (result.get("error") or "failed")
    return view.get("error") or view.get("state") or "?"


def watch_agent_page_scrolled(q):
    """The person watches the agent's page and the agent has scrolled it to the bottom."""
    q.see(("All Chats", "Все чаты"), timeout=20)
    q.step("The bot opens the long page as a task (the bot's turn)")
    opened = q.seed("agent_command", action="open", url=URL, task=TASK, title=TITLE, timeout_ms=120000)
    if q.wait_for(("Allow Browser", "Разрешить доступ"), ocr="only", timeout=20):
        time.sleep(0.8)
        q.tap_text(ALLOW, exact=True)
    view = q.seed("agent_result", id=opened["id"], wait=40)
    q.check(view.get("state") == "done" and (view.get("result") or {}).get("ok"), "the bot's open answers ok: %r" % view)
    q.step("Watch the agent's page: its floating pill")
    q.tap_text(PILL, timeout=15)
    q.see(BAR, ocr=False, timeout=15)
    q.see(FIRST, ocr="only", exact=True, timeout=10)
    q.step("The agent scrolls its page to the bottom (the bot's turn)")
    got = bot(q, "scroll", args={"direction": "bottom"})
    q.check(got == "ok", "the bot's scroll answers ok: %r" % got)
    time.sleep(1.0)
    q.not_see(FIRST, ocr="only", exact=True, timeout=3)
    q.see(BAR, ocr=False, timeout=4)


def agent_still_on(q):
    """Still true: the agent's task goes on after the minimize (its next command answers), and its pill is back."""
    q.step("The agent's next command still runs (the bot's turn)")
    got = bot(q, "status")
    q.check(got == "ok", "the agent's status answers ok after the minimize: %r" % got)
    q.see(PILL, ocr="only", timeout=10)


def end_task(q):
    """SETUP: the bot closes its page, so the next run starts from nothing."""
    try:
        bot(q, "close", wait=15)
    except Exception as e:  # noqa: BLE001 — cleanup only
        q.log("close: %s" % e)
