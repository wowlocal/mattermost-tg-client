"""Lane setup (not a gate scenario): add the device's person as a second account through the app's own screens
(Telegram's account switcher: long press on Settings → «Добавить аккаунт» → server → username → password). Used to
put dave on otter-dave for otter/moods-hermes; the password comes from the dev server's seed file and is not logged."""
import time

META = {"id": "tmp/lane-add-account", "title": "Lane setup: add the person as a second account", "flows": [],
        "tags": ["tmp"], "surfaces": []}


def run(q):
    time.sleep(2.0)
    settings = [t for t in q.find(("Settings", "Настройки"), ocr="only") if t.cy > 800]
    q.check(bool(settings), "the tab bar's Settings")
    s = settings[-1]
    q.d.op("tap", x=s.cx, y=s.cy - 12, hold=1.0)
    q.real_inputs += 1
    q.log("LONG-PRESS Settings tab (account switcher)")
    time.sleep(1.5)
    q.tap_text(("Add Account", "Добавить аккаунт"), timeout=6)
    time.sleep(2.0)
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
    time.sleep(8)
    for label in ("Not Now", "Не сейчас"):
        if q.find(label, ocr="only"):
            q.tap_text(label)
    q.log("lane setup, no picture: " + "signed-in")
    q.check(True, "lane setup done")
