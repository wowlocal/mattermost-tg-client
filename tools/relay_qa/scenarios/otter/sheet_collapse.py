"""OTTER-F5: tap the otter on Settings ▸ Уведомления → the agent's sheet with «Контекст · Настройки › Уведомления», no
otter while it is up → type without sending, swipe the sheet down → it shrinks into the otter, no minimized bar,
Settings ▸ Уведомления unchanged → tap the otter → the same sheet, the text still there → ✕ → the otter is back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (BOT, H, OTTER, close_sheet, composer, expect, otter, reset, settings_page, to_root)  # noqa: E402

META = {"id": "otter/sheet-collapse", "title": "The otter opens the agent's sheet; the sheet collapses back into it",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F5"], "tags": ["otter", "agent-control", "smoke"],
        "surfaces": [OTTER, "relay-agent-sheet"]}

DRAFT = "привет выдра"


def run(q):
    reset(q)
    settings_page(q, "Notifications and Sounds", "Уведомления и звуки")
    q.see(q.L("Notifications", "Уведомления"), timeout=4)
    H(q)
    q.flow_begin("OTTER-F5", "tap → sheet → collapse → tap → same sheet")
    q.tap(id=OTTER)
    time.sleep(1.8)
    q.see(id="relay-agent-sheet", timeout=6)
    q.not_see(id=OTTER, timeout=2)
    q.shot("sheet-open")
    time.sleep(4.0)  # the context toast goes first
    c = composer(q)
    q.tap_xy(c.cx, c.cy, "the sheet's composer (Telegram's TextArea, no label)")
    time.sleep(1.5)
    q.paste(DRAFT)
    time.sleep(0.8)
    sheet = q.see(id="relay-agent-sheet", timeout=5)
    # From the card's header: the phone's card, or the iPad's form sheet (AGEN-017).
    q.swipe("down", at=(sheet.x + sheet.w / 2, sheet.y + 40), distance=0.65 if q.screen_w < 700 else 0.5)
    time.sleep(1.8)
    q.not_see(id="relay-agent-sheet", timeout=3)
    otter(q)
    q.not_see(BOT, below=q.screen_h - 130, ocr="only", timeout=2)  # no Telegram minimized bar
    q.see(q.L("Notifications", "Уведомления"), timeout=4)
    q.shot("collapsed-into-otter")
    q.tap(id=OTTER)
    time.sleep(1.8)
    q.see(id="relay-agent-sheet", timeout=6)
    kept = any(DRAFT[:8] in (e.value or "") for e in q.find(type="TextArea"))
    expect(q, kept, "the sheet came back without the text typed in it")
    q.shot("sheet-again")
    # Leave no draft in the agent's topic for later scenarios.
    c = composer(q)
    q.tap_xy(c.cx, c.cy, "the sheet's composer")
    q.clear(30)
    close_sheet(q)
    q.not_see(id="relay-agent-sheet", timeout=2)
    otter(q)
    q.not_see(BOT, below=q.screen_h - 130, ocr="only", timeout=2)
    q.shot("closed")
    to_root(q, "chats")
