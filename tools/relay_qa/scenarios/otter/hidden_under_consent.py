"""OTTER-F12 / decision 5 (QA, black box): Telegram's alert «Разрешить доступ к браузеру?» (the agent's first browser
command) is in front of everything, so the otter steps aside while it is up and takes no taps; it comes back after
the person answers. The bot's side is the plugin's real command (SEED); the person's answer is a real tap. SETUP
`agent-browser do=forget` makes the bot not-yet-allowed, so the command asks (as browser/_consent_common.reset)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, close_sheet, expect, otter, otter_or_none, reset, tab, to_root  # noqa: E402

META = {"id": "otter/hidden-under-consent", "title": "The otter steps aside for the agent's permission alert",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F12"], "tags": ["otter", "regression", "ipad"], "bugs": ["OTTE-003"],
        "surfaces": [OTTER]}

TITLE = ("Allow Browser", "Разрешить доступ")


def run(q):
    reset(q)
    q.setup("agent-browser", do="forget")
    time.sleep(1.0)
    to_root(q, "chats")
    tab(q, "Chats", "Чаты")
    H(q)
    before = otter(q)
    q.flow_begin("OTTER-F12", "the agent's permission alert hides the otter")
    cmd = q.seed("agent_command", action="open", url="http://127.0.0.1:8895/github.html", title="otter consent",
                 timeout_ms=60000)
    try:
        q.see(TITLE, ocr="only", timeout=25)
        time.sleep(1.0)
        q.shot("consent-alert")
        still = otter_or_none(q)
        q.log("otter under the alert: %r" % (still,))
        # A person taps where the otter is drawn: the alert is modal, nothing behind it may react.
        q.tap_xy(before.cx, before.cy, "where the otter is, while the alert is up")
        time.sleep(1.5)
        sheet = q.find(id="relay-agent-sheet")
        if sheet:
            q.shot("sheet-under-alert")
        # Telegram's alert closes on a tap outside it (as «Отмена»); if it is still up, «Отмена».
        if q.wait_for(TITLE, ocr="only", timeout=2):
            q.tap_text(q.L("Cancel", "Отмена"), exact=True)
        time.sleep(1.5)
        if sheet:
            close_sheet(q)
        expect(q, not sheet, "a tap on the otter behind the permission alert opened the agent's sheet")
        expect(q, still is None, "the otter stays on screen over/behind the permission alert (%s)" % (still.value if still else ""))
        otter(q)
        q.shot("after-cancel")
    finally:
        q.seed("agent_cancel", id=cmd["id"])
        q.setup("agent-browser", do="forget")
    to_root(q, "chats")
