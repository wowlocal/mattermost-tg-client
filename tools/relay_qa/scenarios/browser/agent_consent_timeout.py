"""CONSENT-F7: nobody answers until the command's deadline: the alert leaves by itself, the bot gets `denied` (or
`timeout` when it stopped waiting first), and it does not come back (docs/relay-consent-alert.md)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import TITLE, alert_gone, ask, expect_outcome, open_bot_dm, reset, see_alert  # noqa: E402

META = {
    "id": "browser/agent-consent-timeout",
    "title": "The permission alert leaves at the bot's deadline",
    "spec": "docs/relay-consent-alert.md",
    "flows": ["CONSENT-F7"],
    "tags": ["browser", "agent"],
}


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("CONSENT-F7", "nobody answers until the deadline")
    cid = ask(q, timeout_ms=40000)
    see_alert(q)
    q.shot("alert-before-deadline")
    expect_outcome(q, cid, ("denied", "timeout"), wait=60)
    alert_gone(q, timeout=6)
    time.sleep(2.0)
    q.not_see(TITLE, ocr="only", timeout=3)
    q.see(("Voice message", "Голосовое сообщение"), timeout=4)
    q.shot("after-deadline")
    reset(q)
