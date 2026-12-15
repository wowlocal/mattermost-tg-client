"""AC-NAV-F4: the person types in another chat; the agent's navigation becomes a banner, the draft stays, and a tap on
the banner goes there."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, hold, open_chat, screen, ui  # noqa: E402

META = {
    "id": "agent-control/nav-typing-banner",
    "title": "Typing elsewhere: a banner instead of a jump, draft kept",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F4"],
    "tags": ["agent-control", "navigation"],
    "surfaces": ["relay-agent-nav-banner"],
}


def run(q):
    hold(q)
    chat_list(q)
    open_chat(q, "Off-Topic")
    # The composer (its TextArea has no label in Telegram's tree; a draft from an earlier run hides the placeholder,
    # and the agent's minimized bar may sit below it).
    q.tap(type="TextArea")
    q.paste("черновик")
    before = screen(q)
    out = ui(q, "ui_navigate", route={"to": "settings", "page": "appearance"})
    expect(q, out.get("outcome") == "banner" and out.get("busy") == "typing", "not a banner while typing: %s" % out)
    expect(q, screen(q).get("channel") == before.get("channel"), "the screen changed while typing")
    q.see("черновик", timeout=4)
    q.shot("typing-banner")
    q.tap(id="relay-agent-nav-banner")
    time.sleep(1.5)
    expect(q, screen(q).get("page") == "appearance", "the banner did not open Appearance")
    q.back()
    time.sleep(1.0)
    q.see("черновик", timeout=4)
    hold(q, False)
