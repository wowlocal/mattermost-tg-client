"""Lane teardown (not a gate scenario): sign the active account out (Settings › Изм. › Выйти), so a lent account
added by tmp/lane-add-account leaves the lane; the lane's own account stays."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "home-widgets"))
from sign_out import log_out  # noqa: E402

META = {"id": "tmp/lane-sign-out-active", "title": "Lane teardown: sign the active account out", "flows": [],
        "tags": ["tmp"], "surfaces": []}


def run(q):
    q.see(("Chats", "Чаты"), ocr="only", timeout=15)
    log_out(q)
    q.log("lane setup, no picture: " + "signed-out")
    q.check(True, "lane teardown done")
