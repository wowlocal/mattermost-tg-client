"""After logging out and in again in one run, the band shows the new session's cards (a card the bot posts then).

QA 2026-12-14 (H14, HUB-016): the band stayed bound to the old account's store: new cards never came and Remove
went nowhere."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import card_id, open_band, post, start  # noqa: E402

META = {
    "id": "hub/relogin-band",
    "title": "Log out and in: the band follows the new session",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F8"],
    "tags": ["hub", "regression"],
    "bugs": ["HUB-016"],
    "surfaces": ["relay-hub-card-"],
}


# Lanes whose simulator also holds another agent's account (devices.json notes): logging the person out there makes
# Relay switch to that account (carol on rc-qa, bob on rc-qa-max), which no scenario may use. Run HUB-F8 on a
# single-account lane.
MULTI_ACCOUNT_LANES = ("rc-qa", "rc-qa-max")


def run(q):
    if q.variant.get("device") in MULTI_ACCOUNT_LANES:
        q.fail("HUB-F8 needs a single-account device: %s also holds another agent's account, which a logout "
               "would switch to" % q.variant.get("device"))
    start(q, "qa-a")
    server, username, password = q.person_login()
    q.flow_begin("HUB-F8", "log out, log in, the bot posts")
    open_band(q)
    q.see(id=card_id("qa-a"))
    q.setup("logout", username=username)
    q.step("Log in again through Relay's own screens")
    q.tap(("Server address", "Адрес сервера"), type="TextField", timeout=15)
    q.type(server)
    q.tap(("Connect", "Подключиться"), exact=True)
    q.tap(("Email or username", "Эл. почта или имя пользователя"), type="TextField", timeout=15)
    q.type(username)
    q.tap(("Password", "Пароль"), type="TextField")
    q.type(password, secret=True)
    q.tap(("Log In", "Войти"), exact=True)
    q.see(id="relay-hub-hint", timeout=30)
    for label in ("Не сейчас", "Not Now"):
        if q.find(label, ocr="only"):
            q.tap_text(label)
            break
    q.step("The bot posts QA Beta")
    post(q, "qa-b")
    q.seed("wait", seconds=2.0)
    open_band(q)
    q.see(id=card_id("qa-b"), timeout=10)
    q.shot("band-after-relogin")
