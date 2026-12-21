"""Lane setup for the widget-link scenarios (not a test): the links-ios simulator (ac-1, the otter lanes' qa-otter)
gets dave as a second account, the person the real dev bot answers; `widgets/lane-dave-out` removes it again."""
META = {
    "id": "widgets/lane-dave-in",
    "title": "Lane setup: add dave as a second account (links-ios)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": [],
    "tags": ["lane-setup"],
    "bugs": [],
}


def run(q):
    server, username, password = q.person_login()
    q.setup("add-account")
    q.step("Log in as %s through Relay's own screens" % username)
    q.tap(("Server address", "Адрес сервера"), type="TextField", timeout=15)
    q.type(server)
    q.tap(("Connect", "Подключиться"), exact=True)
    q.tap(("Email or username", "Эл. почта или имя пользователя"), type="TextField", timeout=15)
    q.type(username)
    q.tap(("Password", "Пароль"), type="TextField")
    q.type(password, secret=True)
    q.tap(("Log In", "Войти"), exact=True)
    q.see(("Chats", "Чаты"), exact=True, timeout=30)
    for label in ("Не сейчас", "Not Now"):
        if q.find(label, ocr="only"):
            q.tap_text(label)
            break
    q.shot("dave-in")
