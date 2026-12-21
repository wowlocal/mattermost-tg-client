"""Android, AC-SET-F5: the agent mutes a channel for an hour: the server holds the end (mark_unread mention + the
plugin's unmute record), the device reads it back as a timed mute; the agent unmutes it again."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_ac import chat_list, expect, setting, ui  # noqa: E402

META = {
    "id": "android/agent-control-mute",
    "title": "Android: mute a channel for an hour from the agent",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F5"],
    "tags": ["android", "agent-control"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    channel = q.seed("person_post", message="mute test (android)")["channel_id"]
    q.flow_begin("AC-SET-F5", "mute for an hour")
    out = ui(q, "ui_settings_set", id="chat.mute", chat=channel, value="1h")
    expect(q, out.get("ok"), "mute failed: %s" % out)
    q.see(("Town Square", ), timeout=4, ocr="only")
    q.shot("mute-bulletin")
    time.sleep(2.0)
    expect(q, q.seed("member_mark_unread", channel=channel).get("mark_unread") == "mention", "server not muted")
    expect(q, str(setting(q, "chat.mute", chat=channel)).startswith("until"), "not a timed mute here")
    q.step("The person opens the channel: its menu offers Unmute")
    q.tap_text("Town Square", index=0)   # the channel the post just went to is the first row
    time.sleep(1.5)
    q.tap(("More options", "Дополнительные параметры", "Ещё"), exact=True)   # RU: Telegram's own label for the ⋮
    q.see(("Unmute", "Включить уведомления", "Вкл. уведомления"), timeout=4, ocr="only")
    q.shot("chat-menu-unmute")
    q.key("back")
    time.sleep(0.6)
    q.key("back")
    time.sleep(1.0)
    out = ui(q, "ui_settings_set", id="chat.mute", chat=channel, value="off")
    expect(q, out.get("ok"), "unmute failed: %s" % out)
    time.sleep(2.0)
    expect(q, q.seed("member_mark_unread", channel=channel).get("mark_unread") == "all", "server still muted")
