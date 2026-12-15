"""AC-SET-F5: a chat muted for a time by the agent: toast, the muted icon on that chat only, the server says mention
and holds the end; with the debug 2-minute duration the server is back to all without opening the app."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, hold, setting, ui  # noqa: E402

META = {"id": "agent-control/mute-for-hour", "title": "Mute a chat for a time; the server unmutes it at the end",
        "spec": "docs/relay-agent-control.md", "flows": ["AC-SET-F5"], "tags": ["agent-control", "settings"]}


def run(q):
    hold(q)
    chat_list(q)
    channel = q.seed("person_post", message="mute test")["channel_id"]
    q.setup("agent-control", do="mute-duration", seconds="120")
    out = ui(q, "ui_settings_set", id="chat.mute", chat=channel, value="2m")
    expect(q, out.get("ok") and out.get("toast"), "mute failed: %s" % out)
    q.see("Town Square →", timeout=5)  # «Town Square → до 13:34» (the debug duration has no option title)
    q.shot("mute-toast")
    expect(q, q.seed("member_mark_unread", channel=channel).get("mark_unread") == "mention", "server not muted")
    expect(q, str(setting(q, "chat.mute", chat=channel)).startswith("until"), "not a timed mute here")
    q.home()
    time.sleep(170)
    expect(q, q.seed("member_mark_unread", channel=channel).get("mark_unread") == "all", "the server did not unmute at the end")
    q.launch()
    time.sleep(4)
    expect(q, setting(q, "chat.mute", chat=channel) == "off", "still muted here after the end")
    hold(q, False)
