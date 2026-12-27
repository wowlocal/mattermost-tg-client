"""Android, rc-4 (one agent entry at a time): with the otter on there is no round agent button by the tab bar, so its
«hold to speak» moves to the otter's long-press menu: «Сказать голосом» opens the agent's sheet with Telegram's voice
recorder running, locked; «Отмена» cancels and nothing is sent."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import MENU_SPEAK, OTTER, chat_list, ensure_on, expect, screen  # noqa: E402

META = {
    "id": "android/otter-menu-speak",
    "title": "Android: the otter's menu «Сказать голосом» opens the agent's sheet recording",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F8"],
    "tags": ["android", "otter"],
    "platforms": ["android"],
}

CANCEL = ("Cancel", "Отмена", "CANCEL", "ОТМЕНА")   # Telegram-Android writes the recorder's in capitals


def run(q):
    chat_list(q)
    ensure_on(q)
    q.flow_begin("OTTER-F8", "the otter's menu: «Сказать голосом»")
    q.long_press(id=OTTER)
    q.see(MENU_SPEAK, timeout=4, ocr="only")
    q.shot("menu-with-speak")
    q.tap(MENU_SPEAK, ocr="only", timeout=4)
    time.sleep(2.5)
    expect(q, screen(q).get("kind") == "agent_sheet", "the agent's sheet did not open")
    # The recorder's «ОТМЕНА» (capitals; Vision reads its «О» as a Latin O now and then) beside the running timer.
    cancel, deadline = [], time.time() + 6
    while not cancel and time.time() < deadline:
        cancel = [t for t in q.d.texts() if t.cy > q.screen_h * 0.6 and ("тмена" in t.label.lower() or "cancel" in t.label.lower())]
    expect(q, bool(cancel), "the sheet opened without the voice recorder running (no «Отмена» in the input panel)")
    q.shot("sheet-recording")
    q.tap_xy(cancel[-1].cx, cancel[-1].cy, "the recorder's «Отмена»")
    time.sleep(1.2)
    time.sleep(0.5)
    expect(q, not [t for t in q.d.texts() if t.cy > q.screen_h * 0.6 and "тмена" in t.label.lower()], "the recorder is still up after «Отмена»")
    q.key("back")
    time.sleep(1.0)
    chat_list(q)
