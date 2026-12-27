"""A fresh install on an English iPhone is English (docs/relay-ru-locale.md RU-F4): Relay's own login screens, then
Settings, whose Language row reads English. The bundled Russian must not leak into an English phone.

Precondition (the lane, not the scenario): Relay freshly installed (`simctl uninstall`, then `qa.py install`) on a
simulator whose language is English — lane rc-fresh. The scenario logs its person in and out again."""

META = {
    "id": "locale/fresh-install-english",
    "title": "Fresh install on an English iPhone: English login and Settings",
    "spec": "docs/relay-ru-locale.md",
    "flows": ["RU-F4"],
    "tags": ["locale"],
    "run_on": {"device": ["rc-fresh"], "lang": ["en"]},   # the English phone is the precondition
}

import time

RUSSIAN = ["Адрес сервера", "Подключиться", "Войти", "Чаты", "Настройки", "Язык"]


def run(q):
    server, username, password = q.person_login()
    q.flow_begin("RU-F4", "fresh install, English iPhone → English")
    q.step("Relay's login screens are English")
    # A fresh install asks for notifications first (the system's alert, English on this phone).
    for _ in range(8):
        if q.find("Would Like to Send You", ocr="only"):
            q.tap_text("Allow", exact=True)
        elif q.find("Server address", type="TextField"):
            break
        time.sleep(1.0)
    q.tap("Server address", type="TextField", timeout=30)
    for word in RUSSIAN[:3]:
        q.not_see(word, exact=True, ocr="only", timeout=0.5)
    q.shot("login-server")
    q.type(server)
    q.tap("Connect", exact=True)
    q.tap("Email or username", type="TextField", timeout=15)
    q.type(username)
    q.tap("Password", type="TextField")
    q.type(password, secret=True)
    q.tap("Log In", exact=True)
    q.see("Chats", exact=True, ocr="only", timeout=40)
    # The system's notifications alert can come after the login instead of before it (142bee642f), sometimes twice.
    for _ in range(3):
        time.sleep(1.5)
        if not q.find("Would Like to Send You", ocr="only"):
            break
        q.tap_text("Allow", exact=True)
    for label in ("Not Now", "Не сейчас"):
        if q.find(label, ocr="only"):
            q.tap_text(label)
            break
    q.step("Settings → Language reads English")
    q.tap_text("Settings", exact=True)
    q.see("Edit", exact=True, ocr="only", timeout=10)
    for _ in range(5):                        # the Language row is below the account's rows
        if q.find("Language", exact=True, ocr="only"):
            break
        q.swipe("up", distance=0.35)
    q.see("Language", exact=True, ocr="only", timeout=4)
    for word in RUSSIAN[3:]:
        q.not_see(word, exact=True, ocr="only", timeout=0.5)
    q.tap_text("Language", exact=True)
    q.see("English", exact=True, ocr="only", timeout=10)
    q.shot("language-list")
    q.back()
    q.step("Log out again (the lane is the unit-test simulator)")
    q.setup("logout", username=username)
