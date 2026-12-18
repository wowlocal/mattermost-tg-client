"""OTTER-F10 with a real agent task (QA, black box): the dev bot asks the agent browser to open a page (the plugin's
real /v2/commands, as Hermes sends it), not the debug remote's demo strip. While its consent alert or permission card
waits for the person the otter steps aside or says `needsYou`; allowed and working it is `thinking`; the task ends:
then the task is stopped: `idle`. The person's answer is a real tap. The command is cancelled at the end whatever happens.

The lane's person (qa-otter) must be signed in on this device only: the plugin offers a page command to the person's
active device."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import OTTER, expect, reset, tab, to_root, wait_mood  # noqa: E402

META = {"id": "otter/moods-real-task", "title": "The otter follows a real agent command: needs you, thinking, idle",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F10"], "tags": ["otter"], "surfaces": [OTTER]}

CONSENT = ("Allow Browser", "Разрешить доступ")  # the title wraps; OCR reads line by line


def run(q):
    reset(q)
    q.setup("agent-browser", do="island-demo", state="off")
    q.setup("agent-browser", do="forget")
    to_root(q, "chats")
    tab(q, "Chats", "Чаты")
    expect(q, wait_mood(q, "idle", timeout=10), "the otter is not idle before the task")
    q.flow_begin("OTTER-F10", "a real agent command: consent, work, end")
    cmd = q.seed("agent_command", action="open", url="http://127.0.0.1:8895/dns.html", title="otter mood",
                 timeout_ms=60000)
    try:
        flow(q, cmd)
    finally:
        q.seed("agent_cancel", id=cmd["id"])
        time.sleep(1.0)


def flow(q, cmd):
    # The bot is not allowed yet (SETUP forget in run): Telegram's alert asks first (decision 5: the otter steps aside
    # for it, checked by otter/hidden-under-consent); the person allows once.
    q.see(CONSENT, ocr="only", timeout=25)
    q.shot("consent-alert")
    q.tap_text(q.L("Allow", "Разрешить"), exact=True)
    time.sleep(1.0)
    expect(q, wait_mood(q, "thinking", timeout=20), "the otter is not thinking while the agent works")
    q.shot("thinking")
    q.step("The command is over; the task is stopped")
    # SETUP, the bot's side: the plugin's raw command posts no relay_progress, so only Hermes' own end-of-turn progress post can say «✓ Готово»; that end is checked with the real bot, otter/moods-hermes)
    view = q.seed("agent_result", id=cmd["id"], wait=40)
    q.log("command state %r" % view.get("state"))
    q.setup("agent-browser", do="forget")
    expect(q, wait_mood(q, "idle", timeout=10), "the otter did not go back to idle after the agent's task was stopped")
    q.shot("idle-again")
    to_root(q, "chats")
