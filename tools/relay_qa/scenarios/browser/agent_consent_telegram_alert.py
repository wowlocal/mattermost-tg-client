"""BROW-050: the bot's permission question is Telegram's alert, not the custom card (docs/relay-consent-alert.md).

Found on 45a8f9d8ca (UX rc-1): «Agent Browser wants to use your browser» was AgentPresence's card at the top
(`relay-agent-card-consent`) with UIKit's filled/gray buttons, no Telegram dim or motion, over the iPad's address bar.
The owner: "make telegram alert". Now: Telegram's centred alert «Разрешить доступ к браузеру?» with the bot, the site,
this device, the password sentence and the bar, and «Разрешить» / «Разрешить всегда» / «Отмена» stacked.
Then «Отмена» (CONSENT-F4): the bot gets `denied`, the alert leaves, nothing opens.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import (CANCEL, FIXTURES, TITLE, alert_gone, alert_lines, ask, expect_outcome, no_card, open_bot_dm,  # noqa: E402
                             outcome, reset, see_alert, tap_button)

META = {
    "id": "browser/agent-consent-telegram-alert",
    "title": "The bot's permission question is Telegram's alert; Cancel denies",
    "spec": "docs/relay-consent-alert.md",
    "flows": ["CONSENT-F1", "CONSENT-F4", "CONSENT-F8", "CONSENT-F10"],
    "tags": ["browser", "agent", "regression", "ipad"],
    "bugs": ["BROW-050"],
}


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("CONSENT-F1", "a bot the person has not allowed asks to open a page")
    cid = ask(q)
    title = see_alert(q)
    q.shot("consent-alert")
    no_card(q)  # also reads the screen's size
    # Centred over the window (iPhone and iPad alike), not a card at the top nor over the address bar.
    # Telegram's alert left-aligns its title; its stacked buttons are centred in it.
    cancel = q.see(CANCEL, ocr="only", exact=True, timeout=4)
    q.check(abs(cancel.cx - q.screen_w / 2.0) <= 20, "the alert is centred: «%s» at x=%.0f of %.0f" % (cancel.label, cancel.cx, q.screen_w))
    q.check(q.screen_h * 0.2 <= title.cy <= q.screen_h * 0.75, "the alert is in the middle: its title at y=%.0f of %.0f" % (title.cy, q.screen_h))
    texts = alert_lines(q, title)
    body = " ".join(t.label for t in texts)
    q.check("Agent Browser" in body, "the alert names the bot")
    q.check(FIXTURES.split(":")[0] in body, "the alert names the site (%s)" % FIXTURES.split(":")[0])
    # OCR: «IPhone»; on the iPad a line starting «iPad:» is read «Pad:» (rc-3 full run).
    q.check(any(w in body.lower() for w in ("iphone", "ipad", " pad:", "/ pad:")) or "Pad:" in body,
            "the alert says where: this iPhone / iPad")
    q.check(any(w in body for w in ("паролей", "password")), "the password sentence is there")
    cut = [t.label for t in texts if t.label.endswith("…") or t.label.endswith("...")]
    q.check(not cut, "the alert's text is whole: %r" % cut[:2])
    q.check(not any(w in body for w in ("островк", "island")), "no island in the text (BROW-060)")
    q.check(outcome(q, cid, wait=0) == "pending", "the bot's command waits for the person")

    q.flow_begin("CONSENT-F4", "the person taps «Отмена»")
    tap_button(q, CANCEL)
    alert_gone(q)
    expect_outcome(q, cid, "denied")
    q.not_see(TITLE, ocr="only", timeout=2)
    q.shot("after-cancel")
    reset(q)
