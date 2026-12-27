"""Android, OTTER-F8 (hide and bring back): «Скрыть выдру» sends it away with «Выдра спряталась · Вернуть»; after the
toast there is no otter on the chat list, a chat or Settings, the setting is off, and a relaunch keeps it so; the
switch in Settings › Agent brings it back where it was; hidden again, a long press on the round agent button left of
the tabs brings it back too."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_ac import BOT  # noqa: E402
from _android_otter import (CHATS_TAB, HIDDEN_TOAST, MENU_HIDE, OTTER, SWITCH, UNDO, chat_list, corner_of,  # noqa: E402
                            ensure_on, expect, open_agent_settings, open_town_square, otter, place_top_right, setting,
                            tab)

META = {
    "id": "android/otter-hide-restore",
    "title": "Android: hide the otter from its menu, it stays hidden, the switch and the agent button bring it back",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F8"],
    "tags": ["android", "otter"],
    "platforms": ["android"],
}

BROWSER_BUTTON = ("Browser", "Браузер")   # rc-4: the round slot left of the tab bar (TABS-F9)
SHOW_OTTER = ("Show Otter", "Показать выдру")


def hide(q):
    q.long_press(id=OTTER)
    q.tap(MENU_HIDE, ocr="only", timeout=4)


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    q.flow_begin("OTTER-F8", "«Скрыть выдру»")
    hide(q)
    toast = " ".join(t.label for t in q.frame_texts(q.shot("hidden-toast", settle=0.2)))   # one frame: the toast is brief
    expect(q, any(w in toast for w in HIDDEN_TOAST), "no «otter hidden» toast")
    expect(q, any(w in toast for w in UNDO), "no Undo on the toast")
    q.not_see(HIDDEN_TOAST, timeout=8, ocr="only")
    q.not_see(id=OTTER, timeout=2)
    expect(q, setting(q, "relay.otter") is False, "the setting is not off after hiding")
    open_town_square(q)
    q.not_see(id=OTTER, timeout=2)
    q.key("back")
    time.sleep(0.8)
    q.step("A relaunch keeps it hidden")
    q.launch(settle=8.0)
    chat_list(q)
    q.not_see(id=OTTER, timeout=3)
    q.shot("hidden-after-relaunch")
    q.step("Settings › Agent › «Плавающая выдра» on: back top right")
    open_agent_settings(q)
    q.tap(id=SWITCH)
    time.sleep(1.0)
    expect(q, setting(q, "relay.otter") is True, "the switch did not turn the otter on")
    o = otter(q, timeout=6)
    expect(q, o is not None and corner_of(q, o) == "tr", "not back where it was: %r" % o)
    q.shot("switch-on")
    q.key("back")
    time.sleep(0.8)
    q.key("back")
    time.sleep(0.8)
    tab(q, CHATS_TAB)
    time.sleep(1.0)
    chat_list(q)
    q.step("Hidden again; «Показать выдру» in the tab bar's browser button's menu brings it back (rc-4)")
    hide(q)
    q.not_see(id=OTTER, timeout=7)
    q.long_press(BROWSER_BUTTON, exact=True)   # a Hub card «…, Agent Browser» on the chat list also says Browser
    q.tap(SHOW_OTTER, ocr="only", timeout=4)
    o = otter(q, timeout=6)
    expect(q, o is not None, "the agent button's long press did not bring the otter back")
    expect(q, setting(q, "relay.otter") is True, "the setting is not on after the button")
    q.shot("back-from-agent-button")
