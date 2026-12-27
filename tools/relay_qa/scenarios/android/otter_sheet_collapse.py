"""Android, OTTER-F5 (tap opens the sheet, collapse back): a tap on the otter over Settings › Notifications opens the
agent's sheet with the screen as context; the otter is gone while it is up; the person types «привет» without sending
and minimizes (system Back at the sheet's root, Android's swipe-down): the sheet shrinks into the otter, no minimized
bar; the page under it is unchanged; a tap on the otter brings the same sheet back with «привет»; the back arrow
closes it and the otter is back, no bar."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_ac import BOT  # noqa: E402
from _android_otter import (CHATS_TAB, OTTER, SETTINGS_TAB, chat_list, ensure_on, expect, otter, place_top_right,  # noqa: E402
                            screen, tab)

META = {
    "id": "android/otter-sheet-collapse",
    "title": "Android: the otter opens the agent's sheet, which collapses back into the otter with its draft",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F5"],
    "tags": ["android", "otter", "agent-control"],
    "platforms": ["android"],
}

BAR_OPEN = ("Open, " + BOT, "Открыть, " + BOT)
CONTEXT = ("Context", "Контекст")
DRAFT = "privet otter"


def composer_text(q):
    found = q.find(type="TextField")
    return " ".join((e.label or "") + " " + (e.value or "") for e in found)


def sheet_up(q, want=True, timeout=6.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if (screen(q).get("kind") == "agent_sheet") == want:
            return True
        time.sleep(0.6)
    return False


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    tab(q, SETTINGS_TAB)
    time.sleep(1.2)
    q.tap(("Notifications and Sounds", "Notifications", "Уведомления"), exact=True)
    time.sleep(1.5)
    page = ("Notifications and Sounds", "Notifications", "Уведомления и звуки", "Уведомления")
    q.see(page, timeout=4)
    q.flow_begin("OTTER-F5", "tap the otter: the agent's sheet with the screen as context")
    q.tap(id=OTTER)
    expect(q, sheet_up(q), "the sheet did not open from the otter")
    q.see(CONTEXT, timeout=5, ocr="only")
    q.not_see(id=OTTER, timeout=2)
    q.shot("sheet-open")
    q.tap(type="TextField")
    # The draft: the spec's «привет», in Latin letters (the emulator's paste of Cyrillic does not reach the field).
    q.type(DRAFT)
    q.step("Minimize: the sheet goes into the otter, not Telegram's bar")
    q.key("back")  # the keyboard
    time.sleep(0.6)
    if screen(q).get("kind") == "agent_sheet":
        q.key("back")  # the sheet's root: minimize
    time.sleep(1.5)
    expect(q, sheet_up(q, want=False), "the sheet is still up after minimizing")
    o = otter(q, timeout=5)
    expect(q, o is not None, "no otter after the sheet collapsed")
    q.not_see(BAR_OPEN, timeout=2)
    q.see(page, timeout=4)  # the page under is unchanged
    q.shot("collapsed-into-otter")
    q.step("Tap the otter: the same sheet with the draft")
    q.tap(id=OTTER)
    expect(q, sheet_up(q), "the otter did not bring the sheet back")
    field = composer_text(q)
    expect(q, DRAFT in field.lower(), "the draft is not in the sheet's composer: %r" % field)
    q.shot("sheet-again-with-draft")
    q.step("Clear the draft, close with the back arrow: the otter is back, no bar")
    q.tap(type="TextField")
    for _ in range(len(DRAFT) + 2):
        q.key("delete", settle=0.1)
    q.key("back")
    time.sleep(0.5)
    q.tap(("Go back", "Назад"), exact=True)
    time.sleep(1.5)
    expect(q, sheet_up(q, want=False), "the back arrow did not close the sheet")
    expect(q, otter(q, timeout=5) is not None, "no otter after closing the sheet")
    q.not_see(BAR_OPEN, timeout=2)
    q.shot("closed")
    q.key("back")
    time.sleep(0.8)
    tab(q, CHATS_TAB)
