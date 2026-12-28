"""AC-NAV-F3: from the agent's DM, `to: settings, setting: notifications.push` → Settings ▸ Уведомления pushed on the
DM's stack with the Push row in view (flashing); Back returns to the DM."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import BOT, close_bar_if_any, expect, hold, screen, to_root, ui  # noqa: E402

META = {
    "start_at_chats": True,
    "id": "agent-control/nav-settings-row",
    "title": "Navigate to a setting from the DM: its row in view; Back returns",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F3"],
    "tags": ["agent-control", "navigation", "smoke"],
}


def run(q):
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    q.tap(BOT)
    time.sleep(1.8)
    dm = screen(q)
    expect(q, dm.get("kind") in ("chat", "thread"), "the agent's DM is not open: %s" % dm)
    q.flow_begin("AC-NAV-F3", "the agent takes the person to the Push setting")
    out = ui(q, "ui_navigate", route={"to": "settings", "setting": "notifications.push"})
    expect(q, out.get("ok") and out.get("outcome") == "opened", "navigate did not open: %s" % out)
    time.sleep(0.6)
    q.shot("row-flash")
    rows = q.wait_for(q.L("Push Notifications and Mentions", "Push-уведомления и упоминания"), timeout=6)
    expect(q, bool(rows) and 80 < rows[0].cy < q.screen_h - 40, "the Push row is not in view: %r" % rows)
    q.see(q.L("Notifications", "Уведомления"), timeout=3)
    now = screen(q)
    # What the person sees decides (title Уведомления, the Push row in view); the descriptor's page for it is
    # «push» here and «other» when the page is opened by hand (bug filed with agent-control/screen-by-hand).
    expect(q, now.get("kind") == "settings", "not on a Settings page: %s" % now)
    q.shot("settings-row")
    q.back()
    time.sleep(1.2)
    back = screen(q)
    expect(q, back.get("channel") == dm.get("channel") and back.get("kind") == dm.get("kind"),
           "Back did not return to the DM: %s" % back)
    q.shot("back-in-dm")
