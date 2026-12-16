"""AC-SET-F10: Settings ▸ Оформление ▸ Размер текста is open; the agent sets the text size one step larger → the open
screen follows in place (the «Системный размер текста» switch goes off, the size moves), no reload; and the screen's
own Apply then keeps the agent's value (a stale screen would silently put the old size back)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import close_bar_if_any, expect, hold, screen, setting, settings_page, to_root, ui  # noqa: E402

META = {
    "id": "agent-control/live-screen",
    "title": "An open Text Size screen follows the agent's change; its Apply keeps it",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F10"],
    "tags": ["agent-control", "settings", "regression"],
    "bugs": ["AGEN-009"],
    "surfaces": ["relay-agent-toast"],
}


def system_switch(q):
    # Telegram's English string is «User System Text Size» (Appearance.TextSize.UseSystem, upstream's spelling).
    rows = q.wait_for(q.L(("User System Text Size", "Use System Text Size"), "Системный размер текста"), timeout=5)
    expect(q, bool(rows), "no «system text size» row on the Text Size screen")
    boxes = [e for e in q.find(type="CheckBox") if abs(e.cy - rows[0].cy) < 20]
    return (boxes[0].value if boxes else rows[0].value) or ""


def run(q):
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    if setting(q, "appearance.text_size") != "system":
        ui(q, "ui_settings_set", id="appearance.text_size", value="system")
        time.sleep(6.5)
    settings_page(q, "Appearance", "Оформление")
    q.tap(q.L("Text Size", "Размер текста"), exact=True)
    time.sleep(1.8)
    before = system_switch(q)
    q.log("system text size switch before: %r" % before)
    expect(q, before in ("1", "Включено", "On"), "baseline: the system size switch is not on (%r)" % before)
    q.shot("text-size-open")
    hold(q)
    q.flow_begin("AC-SET-F10", "the agent sets the text size one step larger while the screen is open")
    out = ui(q, "ui_settings_set", id="appearance.text_size", value="larger")
    expect(q, out.get("ok") and out.get("value") not in (None, "system"), "set larger failed: %s" % out)
    time.sleep(1.5)
    q.see(q.L("Text Size", "Размер текста"), timeout=3)  # still the same screen, no reload or jump away
    q.shot("text-size-after-agent")
    after = system_switch(q)
    q.log("system text size switch after: %r" % after)
    hold(q, False)
    time.sleep(6.5)  # the toast covers Apply; let it go
    q.tap(q.L("Apply", "Применить"), exact=True)
    time.sleep(1.5)
    applied = setting(q, "appearance.text_size")
    q.shot("after-apply")
    try:
        expect(q, after in ("0", "Выключено", "Off"),
               "the open Text Size screen did not follow the agent's change (system switch still %r)" % after)
        expect(q, applied == out.get("value"),
               "Apply on the open screen put the size back: %r -> %r after the agent's %r" % (out.get("value"), applied, out.get("value")))
    finally:
        if setting(q, "appearance.text_size") != "system":
            ui(q, "ui_settings_set", id="appearance.text_size", value="system")
