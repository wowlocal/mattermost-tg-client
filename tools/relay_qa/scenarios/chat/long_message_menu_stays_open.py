"""CHAT-029: a long message's context menu stays open after the person drags it to read the message's start, as in
Telegram. BROW-055's first fix closed any menu less than 35 % on screen when the finger lifted, so a message taller than
~2.5 screens (a 4096-character Telegram message; agent answers often) lost its menu mid-read. The bot posts the message
(SEED); the person's side is real input: a long press on it, drags down over the menu, the lift."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import open_bot_dm  # noqa: E402

META = {
    "id": "chat/long-message-menu-stays-open",
    "title": "A 4096-character message's context menu stays open after dragging it to read the start",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["N7"],
    "tags": ["chat", "regression", "ipad"],
    "bugs": ["CHAT-029"],
}

MENU = ("Copy", "Копировать", "Reply", "Ответить")


def long_text(tag):
    head = "Начало %s. " % tag
    tail = " Конец %s." % tag
    body = ("Длинный ответ агента, абзац за абзацем, чтобы сообщение было выше нескольких экранов. " * 60)
    return head + body[:4096 - len(head) - len(tail)] + tail


def run(q):
    # Letters and digits only: OCR misread «QA-14548.» on the iPhone (final3).
    tag = "QAM%d" % (int(time.time()) % 100000)
    open_bot_dm(q)
    q.step("The bot posts a 4096-character message (SEED)")
    q.seed("bot_post", message=long_text(tag))
    # The tag alone: OCR reads «Конец» and «QA-n.» on separate lines when the bubble wraps there (r14). The chat may be
    # scrolled up (an earlier run read a long message's start; a new message does not pull it down): swipe up to its end.
    time.sleep(3.0)
    for _ in range(12):
        ends = [t for t in q.find(tag, ocr="only") if t.cy > q.screen_h * 0.45]
        if ends:
            break
        q.swipe("up", at=(0.5, 0.6), distance=0.5)
        time.sleep(0.8)
    q.see(tag, timeout=10, ocr="only")
    q.flow_begin("N7", "long press the long message, drag the menu to its start, lift")
    ends = sorted(q.find(tag, ocr="only"), key=lambda t: t.cy)
    q.d.op("tap", x=ends[-1].cx, y=ends[-1].cy, hold=1.0)
    q.real_inputs += 1
    q.see(MENU, ocr="only", timeout=6)
    for _ in range(3):
        q.drag(q.screen_w * 0.5, q.screen_h * 0.25, q.screen_w * 0.5, q.screen_h * 0.85, "drag the menu down to read the start",
               duration=0.8, settle=0.4)
    time.sleep(2.0)
    q.shot("after-lift")
    # Telegram keeps the menu up: the dismiss layer (its accessibility element) and the menu's rows or the message's
    # start are there; before the fix the menu closed itself on the lift.
    # The menu's dismiss layer spans the whole scrolled menu (3320 pt for this message), its centre below the screen, so
    # `find` (on-screen centres only) never lists it: the raw tree is read.
    def menu_open():
        return [e for e in q.screen() if (e.label or "") in ("Dismiss Context Menu", "Закрыть контекстное меню")]
    layer = menu_open()
    q.check(bool(layer), "the menu is still open after the lift (CHAT-029)")
    q.step("Close it as a person does: a tap on the dimmed background")
    if layer:
        q.tap_xy(q.screen_w * 0.5, q.screen_h * 0.04, "the dimmed area above the menu")
        time.sleep(1.0)
    if menu_open():
        q.swipe("up", at=(0.5, 0.5), distance=0.5)
        time.sleep(1.0)
