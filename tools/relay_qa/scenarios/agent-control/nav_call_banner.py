"""AC-NAV-F5: during a call (the debug fake call) the agent's navigation does not move the person: a banner instead,
which opens the target on tap."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import BOT, close_bar_if_any, expect, hold, screen, to_root, ui  # noqa: E402

META = {
    "id": "agent-control/nav-call-banner",
    "title": "In a call: a banner instead of a jump",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F5"],
    "tags": ["agent-control", "navigation"],
    "surfaces": ["relay-agent-nav-banner"],
}


def run(q):
    hold(q)
    to_root(q, "chats")
    close_bar_if_any(q)
    q.tap(BOT)
    time.sleep(1.8)
    dm = screen(q)
    q.setup("agent-browser", do="fake-call", on="1")
    try:
        time.sleep(1.0)
        q.shot("in-call")
        q.flow_begin("AC-NAV-F5", "the agent navigates during a call")
        out = ui(q, "ui_navigate", route={"to": "settings", "page": "appearance"})
        expect(q, out.get("outcome") == "banner" and out.get("busy") == "call", "not a call banner: %s" % out)
        now = screen(q)
        expect(q, now.get("channel") == dm.get("channel") and now.get("kind") == dm.get("kind"),
               "the screen moved during a call: %s" % now)
        banner = q.see(id="relay-agent-nav-banner", timeout=4)
        q.shot("call-banner")
        q.tap(id="relay-agent-nav-banner")
        time.sleep(1.5)
        expect(q, screen(q).get("page") == "appearance", "the banner did not open Appearance")
        q.see(q.L("Appearance", "Оформление"), timeout=4)
        q.shot("banner-opened")
        q.back()
        time.sleep(1.0)
    finally:
        q.setup("agent-browser", do="fake-call", on="0")
        hold(q, False)
