"""CONSENT-F2 and F9: while the alert waits the strip says «Нужны вы»; «Разрешить» lets the bot open its page, the strip
follows the task, and the bot's next command is not asked again (docs/relay-consent-alert.md)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import ALLOW, TITLE, alert_gone, ask, expect_outcome, open_bot_dm, reset, see_alert, tap_button  # noqa: E402

META = {
    "id": "browser/agent-consent-allow",
    "title": "Allow on the permission alert: the page opens, no second question",
    "spec": "docs/relay-consent-alert.md",
    "flows": ["CONSENT-F2", "CONSENT-F9"],
    "tags": ["browser", "agent"],
}


def strip_state(q):
    bars = [e for e in q.screen() if e.id == "relay-agent-status-bar" and e.w > 0]
    return (getattr(bars[0], "value", "") if bars else None), (bars[0].label if bars else "")


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("CONSENT-F9", "the strip while the alert waits")
    cid = ask(q, task="consent-allow", title="Consent allow")
    see_alert(q)
    state, label = strip_state(q)
    q.log("STRIP %r %r" % (state, label))
    q.check(state == "needsYou", "the strip says «Нужны вы» while the question waits: %r %r" % (state, label))
    q.shot("alert-strip-needs-you")

    q.flow_begin("CONSENT-F2", "the person taps «Разрешить»")
    tap_button(q, ALLOW)
    alert_gone(q)
    expect_outcome(q, cid, "ok")
    time.sleep(1.0)
    state, label = strip_state(q)
    q.check(state is not None and state != "needsYou", "the strip follows the task, not a question: %r %r" % (state, label))
    q.shot("after-allow")
    # The bot's next command while its page lives is not asked again.
    cid2 = ask(q, url="http://127.0.0.1:8895/dns.html", task="consent-allow")
    q.not_see(TITLE, ocr="only", timeout=4)
    expect_outcome(q, cid2, "ok")
    reset(q)
