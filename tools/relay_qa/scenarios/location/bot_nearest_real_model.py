"""LOC-F7 and LOC-F9 (docs/relay-location-widgets.md), real model: on the dev bot (relaybrowser, Hermes) the person
asks for a Home Screen widget «ближайшая точка из этого списка… и чтобы отмечать, где уже есть печать» with the
addresses → the bot posts a home list bound to the distance with the toggle (offering how to add it, never claiming it
was added); then «где ближайшая ко мне?» → the bot reads the phone's location once (`client_location`) and names the
nearest point with its distance, without repeating the coordinates.

Lane: a person the dev bot answers (carol, signed in on the rc3-full iPhone as rc3-full-carol); the simulator's
location is central Minsk (53.9023,27.5619: the nearest of the points is «Троицкое предместье», ~950 m)."""
import os
import re
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "home-widgets"))
from _hw_common import open_bot_chat  # noqa: E402

META = {
    "id": "location/bot-nearest-real-model",
    "title": "Real model: a nearest-point list widget from addresses; «где ближайшая?» names it with the distance",
    "spec": "docs/relay-location-widgets.md",
    "flows": ["LOC-F7", "LOC-F9"],
    "tags": ["location", "real-model"],
    "run_on": {"device": ["rc3-full-carol", "rc2-carol"]},
}

POINTS = [
    ("Троицкое предместье", "Минск, ул. Архитектора Заборского, 3"),
    ("Герб города", "Минск, Юрово-Завальная улица, 1"),
    ("Красный костел", "Минск, ул. Захарова, 42"),
    ("Осмоловка", "Минск, ул. Куйбышева, 31"),
    ("Ворота Минска", "Минск, Бобруйская улица, 15"),
    ("Ратуша", "Минск, просп. Дзержинского, 34"),
]
NEAREST = ("Троицк", "Заборского")
CLAIMS = ("добавил на экран", "добавлен на экран", "уже на экране", "виджет добавлен", "я добавил виджет",
          "added it to your home", "is now on your home")


def is_bot(p):
    return p.get("user") == "bot" if "user" in p else not p.get("mine")


def bot_posts_since(q, t0, n=10):
    return [p for p in q.seed("dm_posts", n=n)["posts"] if is_bot(p) and p["create_at"] > t0]


def ask(q, text):
    q.step("Ask the bot: «%s»" % text[:80])
    q.tap(type="TextArea", timeout=8)
    q.paste(text)
    q.key("return")


def run(q):
    q.seed("home_reset")
    q.launch()
    open_bot_chat(q)

    q.flow_begin("LOC-F7", "a widget with the nearest point of the list, and a mark per point")
    slugs = {c.get("slug") for c in q.seed("home_list")["cards"]}
    t0 = int(time.time() * 1000)
    ask(q, "сделай виджет на домашний экран: ближайшая ко мне точка из этого списка, и чтобы отмечать, где уже есть "
           "печать. " + "; ".join("%s — %s" % p for p in POINTS))
    deadline, card = time.time() + 900, None
    while time.time() < deadline and card is None:
        time.sleep(10)
        fresh = [c for c in q.seed("home_list")["cards"] if c.get("slug") not in slugs]
        card = next((c for c in fresh if c.get("template") == "list"), None)
    if card is None:
        q.fail("the bot made no list home card within 15 min (cards: %s)" % [c.get("slug") for c in q.seed("home_list")["cards"]])
    time.sleep(20)                                 # its last words after the tool call
    fields = card.get("fields") or {}
    bind = fields.get("bind") or {}
    q.log("home list: %s" % str(fields)[:400])
    q.check(bind.get("sort") == "distance", "the list is bound to the distance: %s" % bind)
    rows = fields.get("rows") or []
    q.check(len(rows) >= len(POINTS) - 1, "the list has the points (%d rows)" % len(rows))
    q.check(all(isinstance(r.get("lat"), (int, float)) and isinstance(r.get("lon"), (int, float)) for r in rows),
            "every row has coordinates (geocoded)")
    action = fields.get("action") or {}
    q.check(action.get("type") == "toggle", "the rows carry a toggle to mark them: %s" % action)
    text = " ".join(p["message"] for p in bot_posts_since(q, t0)).lower()
    q.log("bot: %s" % text[:400])
    q.check(not any(c in text for c in CLAIMS), "the bot does not claim the widget was added: %r" % text[:300])
    q.see(q.L("Add to Home Screen", "На экран «Домой»"), type="Button", timeout=30)
    q.shot("nearest-list-answer")

    q.flow_begin("LOC-F9", "«где ближайшая?»: the phone's location once, the nearest point and its distance")
    t1 = int(time.time() * 1000)
    ask(q, "а какая из этих точек ближе всего ко мне прямо сейчас?")
    deadline, reply = time.time() + 600, ""
    while time.time() < deadline:
        time.sleep(10)
        posts = bot_posts_since(q, t1)
        if posts:
            time.sleep(15)
            reply = " ".join(p["message"] for p in bot_posts_since(q, t1))
            break
    q.log("bot: %s" % reply[:400])
    q.check(bool(reply), "the bot answered within 10 min")
    q.check(any(n.lower() in reply.lower() for n in NEAREST), "the answer names the nearest point (Троицкое предместье)")
    q.check(bool(re.search(r"\d+([,.]\d+)?\s*(м|км|m|km)\b", reply)), "the answer gives a distance")
    q.check(not re.search(r"53[.,]9\d{2,}|27[.,]5\d{2,}", reply), "the answer does not repeat the coordinates")
    q.see(NEAREST[0], ocr="only", timeout=20)
    q.shot("nearest-answer")
