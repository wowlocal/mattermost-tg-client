"""AC-SET-F9: the agent sets a server preference (notifications.push → mention): toast, Settings ▸ Уведомления ▸ Push
shows it, the server has it. Then, with the network off, the person taps «Отменить»: Telegram's error toast, and the
value stays `mention` everywhere (no silent divergence), also after the network is back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import close_bar_if_any, expect, hold, screen, setting, settings_page, to_root, ui  # noqa: E402

META = {
    "id": "agent-control/set-server-pref",
    "title": "Server preference from the agent; Undo offline fails visibly and changes nothing",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F9"],
    "tags": ["agent-control", "settings"],
    "surfaces": ["relay-agent-toast"],
    # the network conditioner (q.net) exists only on lanes with a net_port in devices.json
    "run_on": {"device": ["qa-hub", "rc-qa", "rc-qa-max", "rc-fix", "ac-1", "rc2", "hw", "rc3-full"]},
}

ERROR_WORDS = ("Не удалось", "Ошибка", "ошибка", "Нет соединения", "Failed", "failed", "Error", "error", "offline",
               "не удалось")


def server_push(q):
    return q.seed("person_notify_props").get("notify_props", {}).get("push")


def read_when_online(q, id, tries=6):
    for _ in range(tries):
        try:
            return setting(q, id)
        except Exception as e:  # noqa: BLE001 - the device is still reconnecting after the outage
            q.log("(device not back yet: %s)" % str(e)[:120])
            time.sleep(5)
    q.fail("the device did not come back online after the outage")


def run(q):
    hold(q, False)
    q.net("pass")
    to_root(q, "chats")
    close_bar_if_any(q)
    if setting(q, "notifications.push") != "all":
        ui(q, "ui_settings_set", id="notifications.push", value="all")
        time.sleep(6.5)
    expect(q, server_push(q) == "all", "baseline: the server's push is not all")
    hold(q)
    q.flow_begin("AC-SET-F9", "the agent sets push to mentions")
    out = ui(q, "ui_settings_set", id="notifications.push", value="mention")
    expect(q, out.get("ok") and out.get("toast") is True, "set failed or no toast: %s" % out)
    q.see(q.L("Undo", "Отменить"), timeout=6)
    q.shot("push-toast")
    time.sleep(1.5)
    expect(q, server_push(q) == "mention", "the server's notify_props.push is not mention")
    q.step("Offline, the person taps «Отменить»")
    q.net("offline")
    time.sleep(2.0)
    q.tap_text(q.L("Undo", "Отменить"))
    errors, seen, shot = [], [], False
    deadline = time.time() + 12.0
    while time.time() < deadline and not errors:
        texts = [t.label for t in q.d.texts()]
        seen.append(" | ".join(texts[-6:]))
        errors = [t for t in texts if any(w in t for w in ERROR_WORDS)]
        if errors and not shot:
            q.shot("undo-offline-error")
            shot = True
        time.sleep(0.5)
    q.log("OCR after the offline Undo: %s" % (errors or seen[-1:]))
    if not shot:
        q.shot("undo-offline")
    q.step("The person looks at Settings ▸ Уведомления ▸ Push while offline: still mentions (taps only)")
    q.tap_text(q.L("Settings", "Настройки"), below=q.screen_h - 160)
    time.sleep(1.2)
    q.swipe("up", distance=0.3)
    q.tap(q.L("Notifications and Sounds", "Уведомления и звуки"), exact=True, below=120, above=q.screen_h - 160)
    time.sleep(1.2)
    q.tap(q.L("Push Notifications and Mentions", "Push-уведомления и упоминания"))
    time.sleep(1.5)
    q.shot("push-page-offline")
    undo_error_visible = bool(errors)
    q.net("pass")
    time.sleep(8.0)
    expect(q, read_when_online(q, "notifications.push") == "mention", "the device's value is not mention after Undo failed")
    expect(q, server_push(q) == "mention", "the server's value changed after a failed Undo")
    time.sleep(10.0)
    expect(q, server_push(q) == "mention" and setting(q, "notifications.push") == "mention",
           "the failed Undo was applied later (silent divergence)")
    q.shot("push-page-online")
    expect(q, undo_error_visible, "no error toast after the Undo failed offline (the person is not told)")
    hold(q, False)
    ui(q, "ui_settings_set", id="notifications.push", value="all")
