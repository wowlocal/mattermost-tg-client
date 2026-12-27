"""The bot's permission question shows its whole text in Russian (rc-1 QA BROW-056; seam chat ↔ browser).

Found on a2f961a130 (Russian): the card «Agent Browser хочет пользоваться вашим браузером» cut its body after four
lines: «…То, что вы вводите в поля паролей, о…». The cut sentence is the one about passwords, the part a person most
needs before allowing. Since BROW-050 the question is Telegram's alert (docs/relay-consent-alert.md), which grows with
its text; the bot's side is the dev bot's command (SEED) instead of a real-model turn. Answers «Отмена».
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import CANCEL, alert_gone, alert_lines, ask, expect_outcome, open_bot_dm, reset, see_alert, tap_button  # noqa: E402

META = {
    "id": "browser/agent-consent-fits",
    "title": "Agent consent alert: the whole text, no cut",
    "spec": "docs/relay-ru-locale.md",
    "flows": ["RU-F7", "G1"],
    "tags": ["browser", "agent", "regression", "ipad"],
    "bugs": ["BROW-056"],
}


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("G1", "a bot task asks to use the browser")
    cid = ask(q)
    title = see_alert(q)
    q.shot("consent")
    lines = alert_lines(q, title)
    cut = [t.label for t in lines if t.label.endswith("…") or t.label.endswith("...")]
    q.check(not cut, "the question's text is whole: %r" % cut[:2])
    body = " ".join(t.label for t in lines)
    q.check(any(w in body for w in ("он не видит", "password fields")), "the password sentence is there in full")
    tap_button(q, CANCEL)
    alert_gone(q)
    expect_outcome(q, cid, "denied")
    reset(q)
