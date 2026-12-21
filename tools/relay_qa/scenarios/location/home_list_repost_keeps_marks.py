"""LOC-F8 (docs/relay-location-widgets.md): the bot posts the list again with a changed detail (the same slug, no
`row_state`) → the person's marks stay: the point marked «Уже есть» stays off the widget and the server still has it
done, while the changed detail shows. Same points, bind and toggle as location/home-list-nearest.

Set-up outside the scenario (Mojo, the lane's simulator), as the runner has no location op:
  simctl location <udid> set 53.9023,27.5619    (central Minsk) before the run (~/relay-builds/rc4-qa/locwatch.sh)."""
import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "home-widgets"))
from _hw_common import place, post_card, server_card, start, to_page, widget_at, widget_sees, widget_text  # noqa: E402

META = {
    "id": "location/home-list-repost-keeps-marks",
    "title": "The bot re-posts the list with a changed detail: the person's «Уже есть» mark stays",
    "spec": "docs/relay-location-widgets.md",
    "flows": ["LOC-F8"],
    "tags": ["home-widgets", "location"],
    "bugs": [],
}

FIXTURE = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "fixtures", "location", "stamps-rows.json")
SLUG = "qa-stamps-repost"
TITLE = "Печати: повтор"
LEAD = "Троицкое предместье"        # the nearest from central Minsk (location/home-list-nearest, LOC-F1)
CHANGED = "обновлено"


def fields(changed=False):
    with open(FIXTURE, encoding="utf-8") as f:
        rows = json.load(f)
    for r in rows:
        r["link"] = {"url": "https://2gis.by/directions/points/%%7C%.6f%%2C%.6f" % (r["lon"], r["lat"]), "open": "app"}
        if changed:
            r["detail"] = "%s · %s" % (r["detail"].split(",")[0], CHANGED)
    return {"rows": rows, "bind": {"sort": "distance", "filter": {"done": False}, "show": ["walk"]},
            "action": {"type": "toggle", "key": "done", "label": "Уже есть"}}


def lead_key():
    with open(FIXTURE, encoding="utf-8") as f:
        return next(r["id"] for r in json.load(f) if LEAD.split()[0] in r["label"])


def row_state(q):
    card = server_card(q, SLUG) or {}
    return (card.get("fields") or {}).get("row_state") or {}


def text_in_widget(q, w, words, exact=False):
    hits = [t for t in widget_text(q, w=w)
            if any((x.lower() == t.label.strip().lower()) if exact else (x.lower() in t.label.lower()) for x in words)]
    return max(hits, key=lambda t: t.cx) if hits else None


def allow_widget_location(q, timeout=4.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if q.find(("Разрешить виджетам", "Allow widgets", "widgets from"), ocr="only"):
            hit = [t for t in q.find(("Разрешить", "Allow"), ocr="only") if t.label.strip() in ("Разрешить", "Allow")]
            if hit:
                b = max(hit, key=lambda e: e.cy)
                q.tap_xy(b.cx, b.cy, "the OS prompt's «Разрешить» (widgets' location)")
                time.sleep(1.5)
                return True
        time.sleep(0.6)
    return False


def refresh(q):
    """Relay in front (it pulls the cards and takes a fresh fix), then Home, page 2."""
    q.launch()
    time.sleep(3.0)
    allow_widget_location(q)
    to_page(q, 2)
    time.sleep(3.0)


def run(q):
    key = lead_key()
    q.launch()
    allow_widget_location(q, timeout=6.0)
    start(q, [(SLUG, TITLE, "list", fields(), {"icon": "📍"}, {})])
    q.step("The medium widget with the list: the nearest point not marked leads")
    idx = place(q, TITLE, "m")
    refresh(q)
    w = widget_at(q, idx)
    widget_sees(q, LEAD, w=w, timeout=40)
    q.shot("list-before-mark")

    q.step("The person marks the lead «Уже есть» (online)")
    button = text_in_widget(q, w, ["Уже есть"], exact=True)
    if not button:
        q.fail("no «Уже есть» on the widget")
    q.tap_xy(button.cx, button.cy, "«Уже есть» on the lead point")
    deadline = time.time() + 25
    while time.time() < deadline and (row_state(q).get(key) or {}).get("done") is not True:
        time.sleep(1.0)
    marked = row_state(q)
    q.check((marked.get(key) or {}).get("done") is True, "the server has %s done: %s" % (LEAD, marked))
    refresh(q)
    w = widget_at(q, idx)
    q.check(text_in_widget(q, w, [LEAD]) is None or text_in_widget(q, w, ["Вернуть"]) is not None,
            "the marked point left the lead (or the undo line names it)")

    q.flow_begin("LOC-F8", "the bot posts the list again with a changed detail: the mark stays")
    post_card(q, SLUG, TITLE, "list", fields(changed=True), {"icon": "📍"})
    time.sleep(2.0)
    after = row_state(q)
    q.check(after == marked, "the re-post kept the person's marks on the server: %s → %s" % (marked, after))
    refresh(q)
    w = widget_at(q, idx)
    widget_sees(q, CHANGED, w=w, timeout=40)
    text = " | ".join(t.label for t in widget_text(q, w=w))
    q.log("after the re-post the widget reads: %s" % text[:300])
    q.check(text_in_widget(q, w, [LEAD]) is None or text_in_widget(q, w, ["Вернуть"]) is not None,
            "the marked point is still off the lead after the re-post: %r" % text[:300])
    q.shot("list-after-repost")
    q.check((row_state(q).get(key) or {}).get("done") is True, "still done on the server after Relay's pull")
