"""CONSENT-F6: the alert is up, the person goes Home and comes back within the command's deadline: the same alert is
there and answering it works (docs/relay-consent-alert.md)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import ALLOW, alert_gone, ask, expect_outcome, open_bot_dm, outcome, reset, see_alert, tap_button  # noqa: E402

META = {
    "id": "browser/agent-consent-background",
    "title": "The permission alert survives Home and back",
    "spec": "docs/relay-consent-alert.md",
    "flows": ["CONSENT-F6"],
    "tags": ["browser", "agent"],
}


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("CONSENT-F6", "Home while the alert is up, then back")
    cid = ask(q, timeout_ms=120000)
    see_alert(q)
    q.home()
    time.sleep(5.0)
    q.check(outcome(q, cid, wait=0) == "pending", "nothing was answered while Relay was away")
    # Back to Relay as the person does, by its icon on the home screen (`launch` would terminate it first).
    # The springboard's icon button (identifier "Relay"); a Relay widget on the page has the same identifier.
    icons = [e for e in q.find(id="Relay") if (e.value or "") not in ("Виджет", "Widget")]
    q.check(bool(icons), "Relay's icon is on the Home Screen page")
    q.tap_xy(icons[0].cx, icons[0].cy, "Relay's icon", settle=3.0)
    see_alert(q, timeout=10)
    q.shot("alert-after-return")
    tap_button(q, ALLOW)
    alert_gone(q)
    expect_outcome(q, cid, "ok")
    reset(q)
