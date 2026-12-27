"""Lane setup (not a gate scenario): log the lane's person in through Relay's own screens after a run that stopped
logged out (home-widgets/sign-out failing between its log out and log in). The password comes from the dev server's
seed file and is not logged."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "home-widgets"))
from sign_out import log_in  # noqa: E402

META = {"id": "tmp/lane-login", "title": "Lane setup: log the person in", "flows": [], "tags": ["tmp"],
        "surfaces": []}


def run(q):
    q.see(("Server address", "Адрес сервера", "Подключиться", "Connect"), ocr="only", timeout=15)
    log_in(q)
    q.see(("Chats", "Чаты"), ocr="only", timeout=30)
    q.check(True, "lane setup done")
