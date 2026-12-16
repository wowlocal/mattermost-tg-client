"""Regression HUB-024: with a Relay passcode set, a tap on the chat list's title locks Relay (Telegram: the title with
its padlock is the lock button), even while the Hub's hint lies over the title. rc-2 put the hint over the title's
text (no avatars left of it) and the tap opened the Hub instead; the Hub stays one tap away on the tab bar."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import start  # noqa: E402

META = {
    "id": "hub/title-locks-with-passcode",
    "title": "Passcode set: the chat list's title locks Relay, the Hub hint does not take the tap",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F1"],
    "tags": ["hub", "regression"],
    "bugs": ["HUB-024"],
    "surfaces": ["relay-hub-hint"],
    "run_on": {"size": ["large", "small", "default"]},
}

CODE = "135790"


def open_passcode_settings(q):
    q.tap_text(q.L("Settings", "Настройки"), exact=True)
    for _ in range(6):
        if q.find(q.L("Privacy and Security", "Конфиденциальность"), ocr="only"):
            break
        q.swipe("up", distance=0.35)
    q.tap_text(q.L("Privacy and Security", "Конфиденциальность"))
    q.tap_text(q.L("Passcode", "Код-пароль"), index=0, timeout=8)
    time.sleep(1.0)


def passcode_off(q):
    q.launch()
    time.sleep(1.5)
    if q.find(q.L("Enter Passcode", "Введите код-пароль"), ocr="only"):
        q.type(CODE, focus_wait=0.5)
        time.sleep(2.0)
    q.tap_text(q.L("Chats", "Чаты"), exact=True)
    time.sleep(1.0)
    open_passcode_settings(q)
    if not q.find(q.L("Turn Passcode Off", "Отключить код-пароль"), ocr="only"):
        q.type(CODE, focus_wait=0.5)      # Telegram asks for the passcode before its settings
        time.sleep(1.5)
    if q.find(q.L("Turn Passcode Off", "Отключить код-пароль"), ocr="only"):
        q.tap_text(q.L("Turn Passcode Off", "Отключить код-пароль"))
        time.sleep(1.2)
        confirm = q.find(q.L("Turn Passcode Off", "Отключить код-пароль"), ocr="only")
        if len(confirm) > 1:              # Telegram's action sheet confirms it
            q.tap_xy(confirm[-1].cx, confirm[-1].cy, "the action sheet's «Отключить код-пароль»")
            time.sleep(1.2)
    q.back()
    q.back()


def run(q):
    start(q, "qa-a")
    q.launch()
    q.tap_text(q.L("Chats", "Чаты"), exact=True)
    q.see(id="relay-hub-hint", timeout=10)      # the hint is there: the tap below has something to lose to
    try:
        q.flow_begin("HUB-F1", "passcode set: the title is Telegram's lock")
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
        time.sleep(1.5)
        title = [t for t in q.find(q.L("Chats", "Чаты"), ocr="only") if t.cy < 140]
        q.check(bool(title), "the chat list's title")
        q.shot("title-with-lock")
        q.step("Tap the title's text")
        q.tap_xy(title[0].cx, title[0].cy, "the chat list's title «%s»" % title[0].label)
        time.sleep(1.5)
        q.see(q.L("Enter Passcode", "Введите код-пароль"), ocr="only", timeout=6)
        q.shot("locked")
        q.type(CODE, focus_wait=0.5)
        time.sleep(2.0)
        q.see(q.L("Chats", "Чаты"), exact=True, ocr="only", timeout=8)
    finally:
        try:
            passcode_off(q)
        except Exception:  # noqa: BLE001 - the original failure is what matters
            pass
    q.step("Passcode off: the title opens the Hub again")
    q.tap_text(q.L("Chats", "Чаты"), exact=True)
    time.sleep(1.0)
    q.see(id="relay-hub-hint", timeout=10)
