"""Setup for the agent-models lane: the lane's person logs in through Relay's own screens (once per fresh install)."""
import time

META = {
    "id": "agent-models/login",
    "title": "The lane's person logs in (setup for the agent-models flows)",
    "spec": "docs/relay-agent-models.md",
    "flows": [],
    "tags": ["agent-models", "setup"],
}


def run(q):
    server, username, password = q.person_login()
    if not any(q.find(t, type="TextField") for t in ("Server address", "Адрес сервера", "Пароль", "Password")):
        q.step("already logged in")
        q.check(True, "logged in")
        return
    if q.find(q.L("Server address", "Адрес сервера"), type="TextField"):
        q.tap(q.L("Server address", "Адрес сервера"), type="TextField", timeout=30)
        q.type(server)
        q.tap(q.L("Connect", "Подключиться"), exact=True)
    q.tap(q.L("Email or username", "Эл. почта или имя пользователя"), type="TextField", timeout=20)
    q.type(username)
    q.tap(q.L("Password", "Пароль"), type="TextField")
    q.type(password, secret=True)
    q.tap(q.L("Log In", "Войти"), exact=True)
    for _ in range(3):
        time.sleep(3)
        if q.find("Allow", exact=True, ocr=True):
            q.tap_text("Allow", exact=True)
    q.see(q.L("Chats", "Чаты"), timeout=40, ocr=True)
    q.shot("logged-in")
