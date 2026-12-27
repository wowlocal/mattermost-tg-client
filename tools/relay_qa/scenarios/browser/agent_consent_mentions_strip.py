"""The bot's permission question points at the strip, not the island the strip replaced (rc-1 QA BROW-060).

Found on 1bcf0ed232: with the strip on by default (owner's option C; the floating island is a debug fallback), the card
said «…коснитесь островка вверху экрана, чтобы смотреть или взять управление» — there is no island to touch; the
agent's state is the call-bar strip at the top. Since BROW-050 the question is Telegram's alert
(docs/relay-consent-alert.md); the bot's side is the dev bot's command (SEED). Answers «Отмена».
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import CANCEL, alert_gone, alert_lines, ask, expect_outcome, open_bot_dm, reset, see_alert, tap_button  # noqa: E402

META = {
    "id": "browser/agent-consent-mentions-strip",
    "title": "Agent consent alert names the strip, not the island",
    "spec": "docs/relay-ru-locale.md",
    "flows": ["RU-F7", "G1"],
    "tags": ["browser", "agent", "regression", "ipad"],
    "bugs": ["BROW-060"],
}


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("G1", "a bot task asks to use the browser")
    cid = ask(q)
    title = see_alert(q)
    q.shot("consent")
    body = " ".join(t.label for t in alert_lines(q, title))
    q.check(not any(w in body for w in ("островк", "the island")), "the alert does not send the person to an island: %r" % body[:160])
    q.check(any(w in body for w in ("полоск", "the bar")), "the alert points at the bar at the top: %r" % body[:160])
    tap_button(q, CANCEL)
    alert_gone(q)
    expect_outcome(q, cid, "denied")
    reset(q)
