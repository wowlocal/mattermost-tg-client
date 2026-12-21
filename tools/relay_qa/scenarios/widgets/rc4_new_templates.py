"""iOS: Vladimir's new chat cards (rc-4) as the real model posted them: calculator, photo cards, carousel (see
_rc4_templates.py). Lane rc-fresh: the scenario logs its person in and out again (the lane's rule)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import open_bot_dm  # noqa: E402
from _rc4_templates import run_cards  # noqa: E402

META = {
    "id": "widgets/rc4-new-templates",
    "title": "rc-4: the real model's calculator, photo cards and carousel draw and respond (iOS)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["VLAD-W1", "VLAD-W2", "VLAD-W3"],
    "tags": ["widgets", "rc4"],
    "run_on": {"device": ["rc-fresh"]},
}


def login(q):
    server, username, password = q.person_login()
    for _ in range(8):
        if q.find("Would Like to Send You", ocr="only"):
            q.tap_text("Allow", exact=True)
        elif q.find("Server address", type="TextField") or q.find(("Chats", "Чаты"), exact=True, ocr="only"):
            break
        time.sleep(1.0)
    if q.find(("Chats", "Чаты"), exact=True, ocr="only"):
        return username
    q.tap("Server address", type="TextField", timeout=30)
    q.type(server)
    q.tap("Connect", exact=True)
    q.tap("Email or username", type="TextField", timeout=15)
    q.type(username)
    q.tap("Password", type="TextField")
    q.type(password, secret=True)
    q.tap("Log In", exact=True)
    q.see(("Chats", "Чаты"), exact=True, ocr="only", timeout=40)
    for _ in range(3):
        time.sleep(1.5)
        if not q.find("Would Like to Send You", ocr="only"):
            break
        q.tap_text("Allow", exact=True)
    for label in ("Not Now", "Не сейчас"):
        if q.find(label, ocr="only"):
            q.tap_text(label)
            break
    return username


def run(q):
    username = login(q)
    try:
        open_bot_dm(q)
        run_cards(q)
    finally:
        q.step("Log out again (the lane is the unit-test simulator)")
        q.back()
        q.setup("logout", username=username)
