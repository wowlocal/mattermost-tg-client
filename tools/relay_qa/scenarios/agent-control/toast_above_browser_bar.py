"""Regression AGEN-018: over the browser, the agent's change toast sits above the browser's bottom bar (‹ · address ·
⧉ · ⋯), as it sits above the tab bar, the composer and the minimized bar; it never covers the bar, also while the
address is being edited (rc-2: drawn exactly over Back / address / Tabs / Menu for 5 s)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "browser"))
from _qa_common import close_bar_if_any, expect, hold, setting, to_root, ui  # noqa: E402
from _common import open_browser  # noqa: E402

META = {
    "id": "agent-control/toast-above-browser-bar",
    "title": "Over the browser, the change toast sits above its bottom bar",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-SET-F1"],
    "tags": ["agent-control", "settings", "browser", "regression"],
    "bugs": ["AGEN-018"],
    "surfaces": ["relay-agent-toast", "relay-browser-address"],
    "run_on": {"size": ["default", "small", "large"]},   # the bottom bar is the phone's (iPad keeps Telegram's top bar)
}

SETTING = "notifications.in_app_sounds"
BAR = ("relay-browser-back", "relay-browser-address", "relay-browser-tabs", "relay-browser-menu")


# The toast's text must end well above the bar's controls: its panel reaches ~10 pt below the text, and Telegram keeps
# its toasts 12 pt clear of what they stack on (rc-3: an 8 pt overlap of the panels passed a 4 pt check).
def bar_top(q, ids):
    items = [e for i in ids for e in q.find(id=i)]
    expect(q, bool(items), "the browser's bottom bar is not on screen")
    return min(e.y for e in items), items


def toast_change(q, value, state):
    """The agent changes the setting; its toast must clear the bar. Undo by a real tap."""
    out = ui(q, "ui_settings_set", id=SETTING, value=value)
    expect(q, out.get("toast") is True, "no toast: %s" % out)
    title = out.get("title") or q.L("In-App Sounds", "Звук в приложении")
    toast = q.see(title, ocr="only", timeout=6)
    q.shot(state)
    return toast


def run(q):
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    ui(q, "ui_settings_set", id=SETTING, value=True)
    time.sleep(6.5)                                        # that change's own toast goes first
    open_browser(q)
    time.sleep(1.0)

    q.flow_begin("AC-SET-F1", "the agent changes a setting while the person is on the browser's start page")
    top, items = bar_top(q, BAR)
    q.log("bar: %s" % ", ".join("%s@%d" % (e.id, e.y) for e in items))
    hold(q)
    toast = toast_change(q, False, "toast-over-browser")
    hold(q, False)
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(1.0)
    expect(q, toast.y + toast.h < top - 14,
           "the toast (text %d–%d) covers the browser's bar (top %d)" % (toast.y, toast.y + toast.h, top))
    expect(q, setting(q, SETTING) is True, "Undo did not restore the setting")
    time.sleep(5.5)                                        # the turn's toast slot frees

    q.step("The address being edited: the toast stays above the field")
    q.tap(id="relay-browser-address")
    q.see(id="relay-browser-address-field", timeout=6)
    top, items = bar_top(q, ("relay-browser-address-field", "relay-browser-address-cancel"))
    hold(q)
    toast = toast_change(q, False, "toast-over-address-field")
    hold(q, False)
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(1.0)
    expect(q, toast.y + toast.h < top - 14,
           "the toast (text %d–%d) covers the address field (top %d)" % (toast.y, toast.y + toast.h, top))
    expect(q, setting(q, SETTING) is True, "Undo did not restore the setting")
    q.tap(id="relay-browser-address-cancel")
    time.sleep(0.8)
    # Leave the browser as a person does: ⋯ › Close.
    q.tap(id="relay-browser-menu")
    q.tap_text(q.L("Close", "Закрыть"))
    q.not_see(id="relay-browser-address", timeout=4)
