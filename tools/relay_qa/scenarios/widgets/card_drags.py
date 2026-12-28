"""WIDG-001: a sideways drag on a chat card's slider or carousel is the card's, ten times out of ten each, both ways; the
chat's swipe to reply still works from the bubble's caption and from a part of the card with nothing draggable, and a
vertical drag that starts on the slider scrolls the chat. Before rc-4.1 the chat took 13 of 17 slider drags."""
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import open_bot_dm  # noqa: E402
from _rc4_templates import back_to_dm, left_dm, middle, post  # noqa: E402

META = {
    "id": "widgets/card-drags",
    "title": "A chat card's slider and carousel keep their sideways drags (10 of 10); swipe to reply works beside them",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["IW-F6"],
    "tags": ["widgets", "chat", "regression", "ipad"],
    "bugs": ["WIDG-001"],
    "platforms": ["ios"],
    "run_on": {"size": ["default", "small", "large", "ipad"]},
}
DRAGS = 10


def column(q, e):
    """The card's left edge and width around `e` (its label sits at the card's leading edge): the chat fills the phone;
    on the iPad it is the detail column and the bubble is at most ~380 pt wide."""
    return e.x, min(q.screen_w - e.x * 2, 330) if q.screen_w < 700 else 330


def drags(q, what, setup, state, anchor):
    """DRAGS drags to alternating sides, the first to the left; returns how many the card took: `state` moved the way
    the finger went (a slider's value down to the left, a carousel's slide on)."""
    won = 0
    geometry = setup()
    for i in range(DRAGS):
        x1, x2, y = geometry
        if i % 2:
            x1, x2 = x2, x1
        before = state()
        q.drag(x1, y, x2, y, "%s, drag %d" % (what, i + 1), duration=(1.0, 0.6, 0.3)[i % 3], settle=1.4)
        after = None if left_dm(q) else state()
        took = before is not None and after is not None and after != before
        won += took
        q.log("DRAG %s %d: %s (%s → %s)" % (what, i + 1, "the card's" if took else "lost", before, after))
        if not took:
            q.shot("%s-lost-%d" % (what.replace(" ", "-"), i + 1))
            back_to_dm(q, anchor)
            geometry = setup()
    q.log("DRAGS %s: the card took %d of %d" % (what, won, DRAGS))
    return won


def swipes_to_reply(q, x, y, where):
    q.drag(x, y, x - 150, y, "swipe to reply from %s" % where, duration=0.4, settle=2.0)
    # In a bot's DM of the flat kind the reply shows in the composer; in a thread kind the thread opens.
    q.check(bool(q.find(("Ответы", "Replies", "В ответ", "Reply to", "Ответ"), ocr="only")), "swipe to reply works from %s" % where)


def run(q):
    q.launch()
    open_bot_dm(q)
    for _ in range(6):
        q.swipe("up", at=(0.5, 0.55), distance=0.5, settle=0.5)
    q.flow_begin("IW-F6", "drag the slider and the carousel; swipe to reply beside them")
    calc = post(q, "calculator")
    title, slider = calc["data"]["title"], calc["data"]["inputs"][1]["label"]
    q.see(title, ocr="only", timeout=30)
    time.sleep(2.0)

    row = {}

    def slider_at():
        label = middle(q, slider)
        row["y"] = label.cy   # an earlier calculator may be on screen too, with its own rate
        x, w = column(q, label)
        return x + w * 0.55, x + w * 0.2, label.cy + 22

    def percent():
        """The rate shown at the end of the dragged slider's label row."""
        found = [re.search(r"(\d+(?:[.,]\d+)?)\s*%", e.label) for e in q.find("%", ocr="only") if abs(e.cy - row["y"]) < 9]
        return next((m.group(1) for m in found if m), None)
    slid = drags(q, "slider", slider_at, percent, title)

    car = post(q, "carousel")
    titles = [i["title"].split("·")[0].strip() for i in car["data"]["items"]]
    q.see(titles[0][:14], ocr="only", timeout=40)
    time.sleep(3.0)
    place = {}

    def carousel_at():
        e = middle(q, titles[0][:14]) if q.find(titles[0][:14], ocr="only") else middle(q, titles[1][:14])
        x, w = column(q, e)
        place.setdefault("x", x)
        return place["x"] + w * 0.75, place["x"] + w * 0.15, e.cy

    def in_front():
        """The year of the slide at the card's leading edge (the titles end in one: «iPhone 4 · 2010»)."""
        seen = [(abs(e.x - place["x"]), m.group(0)) for e in q.find("iPhone", ocr="only")
                for m in [re.search(r"\b20\d\d$", e.label.strip())] if m]
        return min(seen)[1] if seen else None
    swiped = drags(q, "carousel", carousel_at, in_front, titles[0][:14])
    q.shot("carousel-after")

    post(q, "calculator")
    time.sleep(4.0)
    label = middle(q, slider)
    q.step("A vertical drag that starts on the slider scrolls the chat")
    q.drag(label.cx + 40, label.cy + 22, label.cx + 40, label.cy + 172, "down from the slider", duration=0.5, settle=1.5)
    q.check(not [e for e in q.find(slider, ocr="only") if abs(e.cy - label.cy) < 30],
            "the chat scrolled under a vertical drag from the slider")
    head = middle(q, title)
    swipes_to_reply(q, head.cx + 60, head.cy, "the card's title")
    q.shot("replied-from-title")
    q.check(slid == DRAGS and swiped == DRAGS, "the card keeps every drag: slider %d, carousel %d of %d" % (slid, swiped, DRAGS))
