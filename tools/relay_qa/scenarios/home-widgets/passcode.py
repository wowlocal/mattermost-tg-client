"""HOME-F13 — passcode: set a Relay passcode and lock Relay (the lock above the chat list) → the widget shows the
locked state («Разблокируйте Relay, чтобы увидеть виджет»; review 11: *locked now*, not *passcode set*) → unlock,
turn the passcode off → the values return on the next foreground."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import place, start, to_page, widget_not_sees, widget_sees  # noqa: E402

META = {
    "id": "home-widgets/passcode",
    "title": "Relay locked with a passcode: the widget shows the locked state; passcode off: values return",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F13"],
    "tags": ["home-widgets"],
    "run_on": {"size": ["large", "small", "default"]},
}

CODE = "135790"
LOCKED = ("Разблокируйте Relay", "Unlock Relay")


def open_passcode_settings(q):
    q.tap_text(q.L("Settings", "Настройки"), exact=True)
    for _ in range(6):
        if q.find(q.L("Privacy and Security", "Конфиденциальность"), ocr="only"):
            break
        q.swipe("up", distance=0.35)
    q.tap_text(q.L("Privacy and Security", "Конфиденциальность"))
    q.tap_text(q.L("Passcode", "Код-пароль"), index=0, timeout=8)
    time.sleep(1.0)


def run(q):
    try:
        _run(q)
    except BaseException:
        # Never leave Relay behind a passcode for the scenarios after this one (a failed run locked the lane).
        try:
            q.launch()
            time.sleep(1.5)
            q.type(CODE, focus_wait=0.5)
            time.sleep(1.5)
            open_passcode_settings(q)
            if not q.find(q.L("Turn Passcode Off", "Отключить код-пароль"), ocr="only"):
                q.type(CODE, focus_wait=0.5)
                time.sleep(1.5)
            q.tap_text(q.L("Turn Passcode Off", "Отключить код-пароль"))
            time.sleep(1.2)
            confirm = q.find(q.L("Turn Passcode Off", "Отключить код-пароль"), ocr="only")
            if len(confirm) > 1:
                q.tap_xy(confirm[-1].cx, confirm[-1].cy, "the action sheet's «Отключить код-пароль» (cleanup)")
        except Exception:  # noqa: BLE001 - the original failure is what matters
            pass
        raise


def _run(q):
    start(q, [("weather", "Погода", "stat", {"value": "−3", "unit": "°C", "caption": "Москва"}, "⛅")])
    place(q, "Погода", "m")
    widget_sees(q, "3°", probe=False)

    q.flow_begin("HOME-F13", "set a passcode and lock Relay")
    q.launch()
    open_passcode_settings(q)
    q.tap_text(q.L("Turn Passcode On", "Включить код-пароль"))
    time.sleep(1.0)
    q.type(CODE, focus_wait=1.0)
    time.sleep(1.0)
    q.type(CODE, focus_wait=0.5)
    q.see(q.L("Turn Passcode Off", "Отключить код-пароль"), ocr="only", timeout=8)
    q.back()
    q.back()
    q.tap_text(q.L("Chats", "Чаты"), exact=True)
    time.sleep(1.0)
    title = [t for t in q.find(q.L("Chats", "Чаты"), ocr="only") if t.cy < 140]
    q.check(bool(title), "the chat list's title")
    # The lock glyph sits just left of the title's text (OCR sometimes takes it into the title): try a few offsets
    # until Telegram's passcode screen shows.
    for dx in (-14, -6, 4):
        q.tap_xy(title[0].x + dx, title[0].cy, "the lock beside «Чаты» (no accessibility element in Telegram's title)")
        time.sleep(1.5)
        if q.find(q.L("Enter Passcode", "Введите код-пароль"), ocr="only") or not q.find(q.L("Chats", "Чаты"), exact=True, ocr="only"):
            break
    q.shot("relay-locked")
    to_page(q, 2)
    widget_sees(q, LOCKED, timeout=20, probe=False)
    widget_not_sees(q, "3°")
    q.shot("widget-locked")

    q.step("Unlock Relay, turn the passcode off")
    q.launch()
    time.sleep(1.5)
    q.type(CODE, focus_wait=0.5)
    time.sleep(2.0)
    open_passcode_settings(q)
    if q.find(q.L("Passcode", "Код-пароль"), ocr="only") and not q.find(q.L("Turn Passcode Off", "Отключить"),
                                                                           ocr="only"):
        q.type(CODE, focus_wait=0.5)      # Telegram asks for the passcode before its settings
        time.sleep(1.5)
    q.tap_text(q.L("Turn Passcode Off", "Отключить код-пароль"))
    time.sleep(1.2)
    confirm = q.find(q.L("Turn Passcode Off", "Отключить код-пароль"), ocr="only")
    if len(confirm) > 1:                  # Telegram's action sheet confirms it
        q.tap_xy(confirm[-1].cx, confirm[-1].cy, "the action sheet's «Отключить код-пароль»")
        time.sleep(1.2)
    q.see(q.L("Turn Passcode On", "Включить код-пароль"), ocr="only", timeout=8)
    to_page(q, 2)
    widget_sees(q, "3°", timeout=30, probe=False)
    q.shot("widget-unlocked")
