"""AC-SET-F6: an irreversible setting is the person's: nothing runs, its row opens; Telegram's own confirm appears only
on the person's tap, and Cancel changes nothing."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import BOT, chat_list, expect, open_chat, screen, ui  # noqa: E402

META = {
    "id": "agent-control/destructive-needs-person",
    "title": "Clear cache: needs_person, the row opens, Cancel",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F6"],
    "tags": ["agent-control", "settings"],
}


def run(q):
    chat_list(q)
    open_chat(q, BOT)  # asked in the agent's DM: the row opens at once
    out = ui(q, "ui_settings_set", id="storage.clear_cache", value="run")
    expect(q, out.get("error") == "needs_person", "clear cache ran or failed differently: %s" % out)
    time.sleep(2.0)
    now = screen(q)
    expect(q, now.get("kind") == "settings" and now.get("page") == "storage", "the storage page did not open: %s" % now)
    q.shot("storage-opened")
    q.tap_text(q.L("Clear Entire Cache", "Очистить весь кэш"))
    time.sleep(1.0)
    q.see(q.L("Cancel", "Отмена"), timeout=4)
    q.tap_text(q.L("Cancel", "Отмена"))
    out = ui(q, "ui_settings_set", id="account.logout", value="run")
    expect(q, out.get("error") == "needs_person", "logout ran: %s" % out)
