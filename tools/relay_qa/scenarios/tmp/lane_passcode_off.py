"""Lane repair (not a gate scenario): a run killed inside home-widgets/passcode* leaves Relay behind the test passcode;
this enters it and turns the passcode off, as those scenarios' own cleanup does."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "home-widgets"))
from passcode_unlock_values_return import CODE, open_passcode_settings  # noqa: E402

META = {"id": "tmp/lane-passcode-off", "title": "Lane repair: turn the test passcode off", "flows": [],
        "tags": ["tmp"], "surfaces": []}


def run(q):
    off = q.L("Turn Passcode Off", "Отключить код-пароль")
    q.launch()
    time.sleep(2.0)
    if q.find(q.L("Enter your Relay Passcode", "Введите код-пароль"), ocr="only"):
        q.type(CODE, focus_wait=0.5)
        time.sleep(2.0)
    open_passcode_settings(q)
    if not q.find(off, ocr="only"):
        q.type(CODE, focus_wait=0.5)
        time.sleep(1.5)
    q.tap_text(off)
    time.sleep(1.2)
    confirm = q.find(off, ocr="only")
    if len(confirm) > 1:
        q.tap_xy(confirm[-1].cx, confirm[-1].cy, "the action sheet's «Отключить код-пароль»")
    time.sleep(1.0)
    q.launch()
    time.sleep(2.0)
    q.see(("Chats", "Чаты"), ocr="only", timeout=10)
    q.log("lane setup, no picture: " + "unlocked")
