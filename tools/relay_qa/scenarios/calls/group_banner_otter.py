"""Regressions CALL-001 and OTTE-020: a group call joined from the chat's banner right after the app starts, and left
while somebody else stays in it. The join connects (it used to time out after 10 s whenever the answer to the server's
first offer was dropped), the otter is not over the call's buttons, and after leaving the banner and the otter are back
(the banner stayed away while one other person was in the call).

bob is the dev server's scripted caller (`q.seed("call_start")`)."""
import datetime
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "otter"))
from _otter_common import OTTER, otter, reset, to_root  # noqa: E402

META = {
    "id": "calls/group-banner-otter",
    "title": "Join a group call from the banner after a start; the otter steps aside; leave: both are back",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F12"],
    "tags": ["calls", "otter", "regression"],
    "bugs": ["CALL-001", "OTTE-020"],
}


def run(q):
    number = datetime.datetime.now().strftime("%H%M%S")
    q.seed("call_start", name="qa-call-%s" % number, display_name="QA call %s" % number)
    join, leave = q.L("Join", "Вступить"), q.L("leave", "выйти")
    try:
        q.launch()
        reset(q)
        to_root(q, "chats")
        q.tap_text(number, timeout=15, below=140)
        otter(q)
        q.step("Join from the banner")
        q.tap_text(join, timeout=10)
        q.not_see(id=OTTER, timeout=3)
        q.see(q.L("2 participants", "2 участника"), ocr="only", timeout=8)
        q.shot("in-the-call")
        q.step("Leave; bob stays: the banner and the otter are back")
        word = q.see(leave, exact=True, ocr="only", timeout=5)
        q.tap_xy(word.cx, word.cy - 40, "the button over «%s»" % leave)
        time.sleep(1.0)
        q.see(join, ocr="only", timeout=6)
        otter(q)
        q.shot("after-leaving")
    finally:
        q.seed("call_stop")
        to_root(q, "chats")
