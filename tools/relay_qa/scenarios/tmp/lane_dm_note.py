"""Lane setup (not a gate scenario): the person writes in the agent's DM itself, so its newest topic is the DM and not a
task's old thread (AGEN-024: the sheet and the chat row follow the newest topic)."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "chat"))
from _chat_common import focus_composer, open_bot_dm  # noqa: E402

META = {"id": "tmp/lane-dm-note", "title": "Lane setup: a message in the agent's DM", "flows": [], "tags": ["tmp"],
        "surfaces": []}


def run(q):
    open_bot_dm(q)
    if q.find(("ответов", "ответа", "replies"), ocr="only", above=170):   # the row opened a thread: up to the DM
        q.back()
        open_bot_dm(q)
    focus_composer(q)
    q.paste("Заметка в личке")
    q.key("return")
    time.sleep(2.0)
    q.log("lane setup, no picture: " + "dm-note")
    q.check(True, "sent")
