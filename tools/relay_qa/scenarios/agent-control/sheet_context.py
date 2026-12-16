"""AC-ANY-F2: on Settings ▸ Уведомления (opened by hand), the person brings up the agent's sheet from Telegram's bar,
asks «что это за настройка?» and sends → the message is in the sheet; on the server the post's
`props.relay_context.screen` says settings / notifications and `device` is this device → closing the sheet shows
Settings ▸ Уведомления unchanged."""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (close_bar_if_any, close_sheet, expect, is_ipad, minimize_sheet, mine_since, now_ms, open_sheet,  # noqa: E402
                        restore_from_bar, screen, send_text, settings_page, to_root)

META = {
    "id": "agent-control/sheet-context",
    "title": "Ask from the sheet over Settings ▸ Notifications: the screen goes with the message",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-ANY-F2"],
    "tags": ["agent-control", "sheet", "smoke", "regression"],
    "bugs": ["AGEN-011"],
    "surfaces": ["relay-agent-sheet", "relay-agent-entry-tabbar"],
}

QUESTION = "что это за настройка?"


def run(q):
    to_root(q, "chats")
    close_bar_if_any(q)
    ipad = is_ipad(q)
    if not ipad:
        open_sheet(q)
        minimize_sheet(q)
    settings_page(q, "Notifications and Sounds", "Уведомления и звуки")
    q.see(q.L("Notifications", "Уведомления"), timeout=4)
    q.shot("notifications-page")
    q.flow_begin("AC-ANY-F2", "the sheet over Settings ▸ Уведомления, a question with its context")
    if ipad:
        # iPad: the sheet cannot minimize into the bar (AGEN-017): it opens from the tab bar's agent button, the
        # page in the detail column under it.
        open_sheet(q)
    else:
        restore_from_bar(q)
    q.see(q.L("Context", "Контекст"), ocr="only", timeout=5)
    ctx = [t.label for t in q.d.texts() if "онтекст" in t.label or "ontext" in t.label]
    q.log("context toast: %s" % ctx)
    q.shot("sheet-context")
    t0 = now_ms()
    send_text(q, QUESTION)
    q.see(QUESTION, ocr="only", timeout=6)
    q.shot("question-sent")
    posts = [p for p in mine_since(q, t0 - 3000) if QUESTION in (p.get("message") or "")]
    expect(q, bool(posts), "the question did not reach the server")
    props = posts[0].get("props") or {}
    rc = props.get("relay_context") or {}
    if isinstance(rc, str):
        rc = json.loads(rc)
    # As built the props are flat: relay_device, relay_screen (the spec's relay_context.device / .screen).
    rc = {"device": rc.get("device") or props.get("relay_device"), "screen": rc.get("screen") or props.get("relay_screen")}
    q.log("relay_context: %s" % json.dumps(rc, ensure_ascii=False)[:400])
    close_sheet(q)
    q.see(q.L("Notifications", "Уведомления"), timeout=4)
    q.not_see(id="relay-agent-sheet", timeout=2)
    q.shot("sheet-closed")
    expect(q, bool(rc.get("device")), "the post carries no relay_context.device")
    scr = rc.get("screen") or {}
    under = scr.get("under") or scr
    expect(q, under.get("kind") == "settings" and under.get("page") == "notifications",
           "the post's context does not say Settings ▸ Уведомления: %s" % json.dumps(scr, ensure_ascii=False)[:300])
