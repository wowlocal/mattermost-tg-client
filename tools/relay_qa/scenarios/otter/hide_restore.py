"""OTTER-F8: long-press → «Скрыть выдру» → the otter leaves; «Выдра спряталась · Вернуть» → no otter on the chat list,
a chat, after a relaunch; the setting is off → Settings ▸ … ▸ Агент ▸ «Плавающая выдра» on → it is back where it was.
Hidden again, a long press on the round agent button brings it back.

rc-4 (one agent entry at a time, the owner: «кнопка в таббаре с агентом дублирует функцию floating кнопки»): the round
agent button left of the tab bar shows only while the otter is off: none with the otter on; it appears when the otter is
hidden, and goes again when its long press brings the otter back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (H, OTTER, agent_button, expect, menu_open, open_chat, otter, otter_state, reset, to_root)  # noqa: E402

META = {"id": "otter/hide-restore", "title": "Hide the otter; it stays hidden; Settings and the agent button bring it back; one agent entry at a time",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F8", "AC-ANY-F1"], "tags": ["otter", "regression"], "surfaces": [OTTER, "relay-agent-entry-tabbar"]}


def hide(q):
    menu_open(q)
    q.tap_text(q.L("Hide Otter", "Скрыть выдру"))
    time.sleep(1.2)
    q.not_see(id=OTTER, timeout=3)


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    before = otter(q)
    q.flow_begin("AC-ANY-F1", "otter on: no round agent button by the tab bar")
    q.not_see(id="relay-agent-entry-tabbar", timeout=2)
    q.shot("otter-on-no-agent-button")
    q.flow_begin("OTTER-F8", "hide, stays hidden, back from Settings and from the agent button")
    hide(q)
    q.see(q.L("Otter hidden", "Выдра спряталась"), ocr="only", timeout=4)
    q.shot("hidden-toast")
    q.flow_begin("AC-ANY-F1", "otter hidden: the round agent button is back")
    q.see(id="relay-agent-entry-tabbar", timeout=4)
    # This device's own value (the person's other devices have their own: the setting is per device).
    expect(q, otter_state(q).get("enabled") is False, "the setting is not off after «Скрыть выдру»")
    time.sleep(5.5)  # the toast goes
    q.not_see(id=OTTER, timeout=1.5)
    open_chat(q, "Town Square")
    q.not_see(id=OTTER, timeout=1.5)
    q.launch()
    time.sleep(4.0)
    q.not_see(id=OTTER, timeout=2)
    to_root(q, "settings")
    q.tap(q.L("Agent Progress", "Ход работы агентов"))
    time.sleep(1.4)
    # The «Агент» row is at the end of the page (Settings › Ход работы агентов › Агент): scrolled into view first.
    agent = q.L("Agent", "Агент")
    rows = []
    for _ in range(5):
        rows = [e for e in q.find(agent) if (e.label or "").split(",")[0].strip() == agent and 120 < e.cy < q.screen_h - 30]
        if rows:
            break
        q.swipe("up", distance=0.35)
        time.sleep(0.8)
    expect(q, bool(rows), "no «%s» row on Ход работы агентов" % agent)
    q.tap_xy(rows[0].cx, rows[0].cy, "the «%s» row (%s)" % (agent, rows[0].label))
    time.sleep(1.4)
    row = q.see(q.L("Floating Otter", "Плавающая выдра"), timeout=4)
    # Telegram's switch row toggles on its switch, at the row's right end.
    q.tap_xy(row.x + row.w - 36, row.cy, "the «Плавающая выдра» switch")
    time.sleep(1.2)
    back = otter(q)
    q.not_see(id="relay-agent-entry-tabbar", timeout=2)
    expect(q, abs(back.x - before.x) <= 4 and abs(back.y - before.y) <= 60, "the otter came back elsewhere (%.0f, %.0f vs %.0f, %.0f)" % (back.x, back.y, before.x, before.y))
    q.shot("back-from-settings")
    to_root(q, "chats")
    hide(q)
    time.sleep(5.5)
    q.see(id="relay-agent-entry-tabbar", timeout=3)
    q.shot("otter-off-agent-button")
    q.long_press(id="relay-agent-entry-tabbar", hold=0.9)
    time.sleep(1.2)
    otter(q)
    q.not_see(id="relay-agent-sheet", timeout=1.5)
    q.not_see(id="relay-agent-entry-tabbar", timeout=2)
    q.shot("back-from-agent-button")
    reset(q)
