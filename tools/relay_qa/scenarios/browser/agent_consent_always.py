"""CONSENT-F3: «Разрешить всегда» saves the bot: after its page closes, and after a relaunch, it is not asked again
(docs/relay-consent-alert.md)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import ALWAYS, TITLE, alert_gone, ask, expect_outcome, open_bot_dm, reset, see_alert, tap_button  # noqa: E402

META = {
    "id": "browser/agent-consent-always",
    "title": "Always Allow on the permission alert is saved, across a relaunch",
    "spec": "docs/relay-consent-alert.md",
    "flows": ["CONSENT-F3"],
    "tags": ["browser", "agent"],
}


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("CONSENT-F3", "the person taps «Разрешить всегда»")
    cid = ask(q, task="consent-always")
    see_alert(q)
    tap_button(q, ALWAYS)
    alert_gone(q)
    expect_outcome(q, cid, "ok")
    q.step("The bot closes its page and opens again")
    close = ask(q, url=None, action="close", task="consent-always")
    expect_outcome(q, close, "ok")
    again = ask(q, task="consent-always")
    q.not_see(TITLE, ocr="only", timeout=5)
    expect_outcome(q, again, "ok")
    q.step("Relaunch Relay; the bot opens again")
    close = ask(q, url=None, action="close", task="consent-always")
    expect_outcome(q, close, "ok")
    q.home()
    q.launch(settle=6.0)  # terminates and launches: a relaunch
    q.see(("Chats", "Чаты", "Voice message", "Голосовое сообщение"), timeout=20)
    after = ask(q, task="consent-always")
    q.not_see(TITLE, ocr="only", timeout=5)
    expect_outcome(q, after, "ok")
    q.shot("always-no-question")
    reset(q)
