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


def run(q):
    start(q, "qa-a")
    server, username, password = q.person_login()
    q.flow_begin("HUB-F8", "log out, log in, the bot posts")
    open_band(q)
    q.see(id=card_id("qa-a"))
    q.setup("logout", username=username)
    q.step("Log in again through Relay's own screens")
    q.tap("Server address", timeout=15)
    q.type(server)
    q.tap("Connect", exact=True)
    q.tap("Email or username", timeout=15)
    q.type(username)
    q.tap("Password", exact=True)
    q.type(password, secret=True)
    q.tap("Log In", exact=True)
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
