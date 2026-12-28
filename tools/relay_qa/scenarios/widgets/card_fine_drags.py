"""WIDG-002: a slowly moving finger on a slider passes the back gesture's 2 pt before the card's 4 pt.

The ordinary swipe may cover 50 pt in its first move. Ask for small steps and check the visible value on
each side of every drag. Stop at the first loss so a subsequent drag back to the same value cannot count twice.
"""
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import open_bot_dm  # noqa: E402
from _rc4_templates import left_dm, middle, post  # noqa: E402

META = {
    "id": "widgets/card-fine-drags",
    "title": "A slider keeps slow drags in both directions, including a fine rightward drag",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["IW-F6"],
    "tags": ["widgets", "chat", "regression", "ipad"],
    "bugs": ["WIDG-002"],
    "platforms": ["ios"],
}


def rate(q, y):
    for _ in range(3):
        for text in q.find("%", ocr="only"):
            if abs(text.cy - y) < 9:
                match = re.search(r"(\d+(?:[.,]\d+)?)\s*%", text.label)
                if match:
                    return float(match.group(1).replace(",", "."))
        time.sleep(0.5)
    q.fail("the slider's percentage is not visible on its label row")


def run(q):
    q.flow_begin("IW-F6", "slow, fine movements across a chat card's slider")
    open_bot_dm(q)
    for _ in range(6):
        q.swipe("up", at=(0.5, 0.55), distance=0.5, settle=0.5)
    data = post(q, "calculator")["data"]
    q.see(data["title"], ocr="only", timeout=30)
    time.sleep(2.0)
    label = middle(q, data["inputs"][1]["label"])
    width = min(q.screen_w - label.x * 2, 330) if q.screen_w < 700 else 330
    low, high, y = label.x + width * 0.2, label.x + width * 0.55, label.cy + 22
    before = rate(q, label.cy)
    for duration in (0.6, 1.0):
        for x1, x2, direction in ((high, low, "left"), (low, high, "right")):
            q.drag(x1, y, x2, y, "slider " + direction, duration=duration, max_step=3, settle=1.4)
            q.check(not left_dm(q), "the drag %s stays in the chat" % direction)
            after = rate(q, label.cy)
            q.log("slider %s %.1f s: %g -> %g" % (direction, duration, before, after))
            q.check(after > before if direction == "right" else after < before,
                    "the slider follows the finger %s (%.1f s, %g -> %g)" % (direction, duration, before, after))
            before = after
    q.shot("fine-right")
    if q.screen_w < 700:
        # A normal back swipe must still start away from the screen edge on the same bubble.
        titles = q.find(data["title"], above=label.y, ocr="only")
        q.check(bool(titles), "the calculator title is visible above the slider")
        title = max(titles, key=lambda e: e.cy)
        q.drag(low, title.cy, q.screen_w * 0.94, title.cy, "back from the title", duration=0.6,
               max_step=3, settle=1.5)
        q.see(id="relay-tabbar-accessory")
        q.see(("Chats", "Чаты"), exact=True, ocr="only")
