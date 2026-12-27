"""OTTER-F8: long-press → «Скрыть выдру» → the otter leaves; «Выдра спряталась · Вернуть» → no otter on the chat list,
a chat, after a relaunch; the setting is off → Settings ▸ … ▸ Агент ▸ «Плавающая выдра» on → it is back where it was.
Hidden again, «Показать выдру» in the long-press menu of the browser button left of the tab bar brings it back (rc-4:
that slot is the person's browser now, the otter the only agent entry; docs/relay-browser-tabs-spec.md TABS-F9)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (H, OTTER, agent_button, expect, menu_open, open_chat, otter, otter_state, reset, to_root)  # noqa: E402

META = {"id": "otter/hide-restore", "title": "Hide the otter; it stays hidden; Settings and the agent button bring it back; one agent entry at a time",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F8"], "tags": ["otter", "regression", "ipad"], "surfaces": [OTTER, "relay-browser-entry-tabbar"]}


def hide(q, toast=False):
    menu_open(q)
    q.tap_text(q.L("Hide Otter", "Скрыть выдру"))
    if toast:   # it lives 5 s: looked for first, the absence after it
        q.at_once()
        q.see(q.L("Otter hidden", "Выдра спряталась"), ocr="only", timeout=4)
        q.shot("hidden-toast")
    time.sleep(1.2)
    q.not_see(id=OTTER, timeout=3)


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    before = otter(q)
    q.flow_begin("OTTER-F8", "hide, stays hidden, back from Settings and from the agent button")
    hide(q, toast=True)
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
    row = q.L("Agent Progress", "Ход работы агентов")
    for _ in range(4):   # below the first screen on an iPhone 17 Pro once the person has an agent (its own rows above)
        rows = q.find(row)
        if rows and rows[0].cy < q.screen_h - 160:
            break
        q.swipe("up", distance=0.25)
    q.tap(row)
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
    expect(q, abs(back.x - before.x) <= 4 and abs(back.y - before.y) <= 60, "the otter came back elsewhere (%.0f, %.0f vs %.0f, %.0f)" % (back.x, back.y, before.x, before.y))
    q.shot("back-from-settings")
    to_root(q, "chats")
    hide(q)
    time.sleep(5.5)
    q.long_press(id="relay-browser-entry-tabbar", hold=0.9)
    q.see(q.L("Show Otter", "Показать выдру"), ocr="only", timeout=5)
    q.tap_text(q.L("Show Otter", "Показать выдру"))
    time.sleep(1.2)
    otter(q)
    q.not_see(id="relay-agent-sheet", timeout=1.5)
    q.shot("back-from-browser-button")
    reset(q)
