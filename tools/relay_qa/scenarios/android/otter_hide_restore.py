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

ASK = ("Ask " + BOT, "Спросить " + BOT)


def hide(q):
    q.long_press(id=OTTER)
    q.tap(MENU_HIDE, ocr="only", timeout=4)


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    q.step("rc-4: one agent entry at a time: no round agent button while the otter is on")
    q.not_see(ASK, timeout=2)
    q.flow_begin("OTTER-F8", "«Скрыть выдру»")
    hide(q)
    q.see(HIDDEN_TOAST, timeout=4, ocr="only")
    q.shot("hidden-toast")
    q.see(UNDO, timeout=2, ocr="only")
    q.not_see(HIDDEN_TOAST, timeout=8, ocr="only")
    q.not_see(id=OTTER, timeout=2)
    expect(q, setting(q, "relay.otter") is False, "the setting is not off after hiding")
    q.see(ASK, timeout=4)   # the round agent button is back while the otter is off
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
    q.step("Hidden again; a long press on the round agent button brings it back")
    hide(q)
    q.not_see(id=OTTER, timeout=7)
    q.long_press(ASK)
    o = otter(q, timeout=6)
    expect(q, o is not None, "the agent button's long press did not bring the otter back")
    expect(q, setting(q, "relay.otter") is True, "the setting is not on after the button")
    q.not_see(ASK, timeout=3)   # and the button goes with it
    q.shot("back-from-agent-button")
