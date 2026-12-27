"""Android, OTTER-F6 (long-press menu): a long press opens Telegram's menu «Спросить про этот экран», «Скрыть выдру»,
«Настройки»; a tap outside closes it and nothing changed; «Настройки» opens Settings › Agent with «Плавающая выдра»
on."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import (MENU_ASK, MENU_HIDE, MENU_SETTINGS, MENU_SPEAK, OTTER, SETTING_ROW, SWITCH, chat_list, corner_of,  # noqa: E402
                            ensure_on, expect, frame_hits, otter, place_top_right, screen, screen_size, setting)

META = {
    "id": "android/otter-menu-settings",
    "title": "Android: the otter's long-press menu; outside closes it; Settings opens the Agent page",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F6"],
    "tags": ["android", "otter", "regression"],
    "bugs": ["OTTE-010"],
    "platforms": ["android"],
}


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    q.flow_begin("OTTER-F6", "long press: Telegram's menu")
    q.long_press(id=OTTER)
    for item in (MENU_ASK, MENU_SPEAK, MENU_HIDE, MENU_SETTINGS):
        q.see(item, timeout=4, ocr="only")
    q.shot("menu")
    q.step("A tap outside closes it; nothing changed")
    w, h = screen_size(q)
    q.tap_xy(w * 0.3, h * 0.7, "outside the menu, on its dim")
    q.not_see(MENU_HIDE, timeout=2, ocr="only")
    o = otter(q)
    expect(q, o is not None and corner_of(q, o) == "tr", "the otter moved or left: %r" % o)
    expect(q, screen(q).get("kind") == "chats", "the screen changed")
    q.step("«Настройки»: Settings › Agent with the otter's switch on")
    q.long_press(id=OTTER)
    q.tap(MENU_SETTINGS, ocr="only", timeout=4)
    time.sleep(1.5)
    q.see(SETTING_ROW, timeout=5)
    switch = q.see(id=SWITCH, timeout=4)
    # OTTE-010: the otter (top right here) keeps below the row its own menu opened: the switch is clear.
    o = otter(q, timeout=4)
    expect(q, o is not None, "no otter on the Agent page")
    row = q.find(SETTING_ROW)
    expect(q, not frame_hits(o, switch), "the otter lies on the «Floating Otter» switch: %r vs %r" % (o, switch))
    if row:
        expect(q, o.y >= row[0].y + row[0].h - 2 or o.y + o.h <= row[0].y, "the otter covers the «Floating Otter» row: %r vs %r"
               % (o, row[0]))
    expect(q, setting(q, "relay.otter") is True, "the otter's setting is not on")
    s = screen(q)
    expect(q, s.get("kind") == "settings" and s.get("page") == "agent", "not on the Agent page: %s" % s)
    q.shot("agent-settings")
    q.key("back")
    time.sleep(1.0)
    chat_list(q)
