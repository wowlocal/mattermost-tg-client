"""HOME-F12 — sign-out (v1 scope: one account; the two-account half is «Later» in the review's v1 scope): a placed
widget → Settings › Изм. › Выйти → the widget shows «Нет доступа · Войдите в Relay» at once → a tap opens Relay →
log in again through Relay's screens → (choose the card again if the widget asks) → it shows the card."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, configure, frontmost_is_relay, open_widget, pick, place, start, to_page, \
    widget_sees, widget_text, widget_at  # noqa: E402

META = {
    "id": "home-widgets/sign-out",
    "title": "Sign out: the widget says «Нет доступа»; sign in again: the card returns",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F12"],
    "tags": ["home-widgets"],
    "run_on": {"device": ["hw", "rc3-full"]},
}

NO_ACCESS = ("Нет доступа", "No access", "Войдите в Relay", "Sign in to Relay")


def log_out(q):
    q.tap_text(q.L("Settings", "Настройки"), exact=True)
    q.tap_text(q.L("Edit", "Изм."), exact=True, timeout=8)
    for _ in range(5):
        if q.find(q.L("Log Out", "Выйти"), exact=True, ocr="only"):
            break
        q.swipe("up", distance=0.4)
    q.tap_text(q.L("Log Out", "Выйти"), exact=True)
    time.sleep(1.5)
    # Telegram's «Выход» sheet (add account, passcode, clear cache…), its red «Выйти» at the bottom, then «Выйти?»
    q.see(q.L("Log out", "Выход"), ocr="only", timeout=8)
    red = [t for t in q.find(q.L("Log Out", "Выйти"), ocr="only") if t.cy > q.screen_h * 0.5]
    q.check(bool(red), "the sheet's «Выйти»")
    q.tap_xy(red[-1].cx, red[-1].cy, "the sheet's «Выйти»")
    time.sleep(1.5)
    q.tap_text("OK", exact=True, timeout=8)
    time.sleep(3)


def log_in(q):
    server, username, password = q.person_login()
    for _ in range(10):
        if q.find(type="TextField"):
            break
        time.sleep(1)
    q.tap(type="TextField", timeout=15)
    q.type(server)
    q.tap(("Connect", "Подключиться"), exact=True)
    q.tap(("Email or username", "Эл. почта или имя пользователя"), type="TextField", timeout=15)
    q.type(username)
    q.tap(("Password", "Пароль"), type="TextField")
    q.type(password, secret=True)
    q.tap(("Log In", "Войти"), exact=True)
    time.sleep(6)
    for label in ("Not Now", "Не сейчас"):
        if q.find(label, ocr="only"):
            q.tap_text(label)


def run(q):
    start(q, [("parcel", "Посылка DHL", "progress", PARCEL, "📦")])
    place(q, "Посылка DHL", "m")
    widget_sees(q, "67%")
    q.flow_begin("HOME-F12", "sign out")
    q.launch()
    log_out(q)
    q.see(("Server address", "Адрес сервера", "Подключиться", "Connect"), ocr="only", timeout=15)
    to_page(q, 2)
    widget_sees(q, NO_ACCESS, timeout=15)
    q.check(not any("67%" in t.label for t in widget_text(q, w=widget_at(q, 0))), "the value is gone")
    q.shot("signed-out")
    # SpringBoard drops taps on the widget for a while after the Home Screen's edit session (the scenario's taps at the
    # widget's middle opened nothing in 20261221-053850-gate-sign-out2, while a tap on its «Нет доступа» line by hand
    # opened Relay in under 5 s): tap the line a person reads, up to three times.
    for attempt in range(3):
        q.tap_text("Нет доступа", timeout=6)
        deadline = time.time() + 12.0
        while not frontmost_is_relay(q) and time.time() < deadline:
            time.sleep(1.5)
        if frontmost_is_relay(q):
            break
        q.log("the tap on «Нет доступа» opened nothing (try %d)" % (attempt + 1))
    q.check(frontmost_is_relay(q), "a tap opens Relay")

    q.step("Sign in again")
    log_in(q)
    to_page(q, 2)
    texts = " | ".join(t.label for t in widget_text(q, w=widget_at(q, 0)))
    if any(x in texts for x in NO_ACCESS + ("Удерживайте", "Выберите")):
        q.step("The widget asks for its card again: Edit Widget → «Посылка DHL»")
        configure(q, 0, "Посылка DHL", current=("Посылка DHL", "Выберите виджет", "Нет доступа"))
        pick(q, "Посылка DHL")
        to_page(q, 2)
    widget_sees(q, "67%", timeout=30)
    q.shot("signed-in-again")
