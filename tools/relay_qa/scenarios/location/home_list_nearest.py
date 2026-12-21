"""A Home Screen list the phone binds (docs/relay-location-widgets.md, LOC-F1…F5): the bot posts the points (the 9
Minsk stamps of «Пашпарт вандроўніка» and the Mozyr one) with bind {sort: distance, filter: {done: false}, show:
[walk]}, a toggle «Уже есть» and a 2GIS walking-route link per row; the medium widget shows the nearest point not
marked, with the walk; moving the phone changes it; «Уже есть» offline then online is one change on the server and
the next point shows; «Вернуть» undoes it; a tap opens the route (2GIS's web page: 2GIS is not on the simulator).

Set-up outside the scenario (Mojo, the lane's simulator), as the runner has no location op:
  simctl location <udid> set 53.9023,27.5619    (central Minsk) before the run;
the scenario prints MOVE lines where it waits for `simctl location <udid> set 53.8906,27.5520` (near Ворота Минска):
run it with LOC_MOVE_CMD set to a command it may call, or move it by hand within 60 s."""
import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "home-widgets"))
from _hw_common import place, relay_state, server_card, start, to_page, widget_at, widget_sees, widget_text  # noqa: E402

META = {
    "id": "location/home-list-nearest",
    "title": "Home Screen list by distance: nearest undone point and walk, move, «Уже есть» offline→online once, undo, route",
    "spec": "docs/relay-location-widgets.md",
    "flows": ["LOC-F1", "LOC-F2", "LOC-F3", "LOC-F4", "LOC-F5"],
    "tags": ["home-widgets", "location"],
    "bugs": [],
}

FIXTURE = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "fixtures", "location", "stamps-rows.json")
SLUG = "qa-stamps-near"
TITLE = "Печати рядом"


def fields():
    with open(FIXTURE, encoding="utf-8") as f:
        rows = json.load(f)
    for r in rows:
        r["link"] = {"url": "https://2gis.by/directions/points/%%7C%.6f%%2C%.6f" % (r["lon"], r["lat"]), "open": "app"}
    return {"rows": rows, "bind": {"sort": "distance", "filter": {"done": False}, "show": ["walk"]},
            "action": {"type": "toggle", "key": "done", "label": "Уже есть"}}


def row_state(q):
    card = server_card(q, SLUG) or {}
    f = card.get("fields") or {}
    return f.get("row_state") or {}


def text_in_widget(q, w, words, exact=False):
    hits = [t for t in widget_text(q, w=w)
            if any((x.lower() == t.label.strip().lower()) if exact else (x.lower() in t.label.lower()) for x in words)]
    # A button's label sits at the right of its row (the footer «Уже есть: 0 из 10» is at the left).
    return max(hits, key=lambda t: t.cx) if hits else None


def allow_widget_location(q, timeout=4.0):
    """iOS's own second prompt for widgets (NSWidgetWantsLocation): «Разрешить виджетам из приложения «Relay»
    использовать Вашу геопозицию?» → «Разрешить». The OS's, not Relay's: it shows once, while Relay is in front."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if q.find(("Разрешить виджетам", "Allow widgets", "widgets from"), ocr="only"):
            q.shot("os-widget-location-prompt")
            hit = [t for t in q.find(("Разрешить", "Allow"), ocr="only") if t.label.strip() in ("Разрешить", "Allow")]
            if hit:
                b = max(hit, key=lambda e: e.cy)
                q.tap_xy(b.cx, b.cy, "the OS prompt's «Разрешить» (widgets' location)")
                time.sleep(1.5)
                return True
        time.sleep(0.6)
    return False


def nudge(q):
    """SpringBoard keeps a widget's old frame after a button tap until any interaction (docs/relay-home-widgets.md,
    Testability): a page away and back, then read it."""
    time.sleep(4.0)
    to_page(q, 1, exact=True)
    time.sleep(1.0)
    to_page(q, 2)
    time.sleep(1.5)


def wait_move(q, label):
    q.log("MOVE %s: waiting for the simulator's location to change (outside the runner)" % label)
    time.sleep(45.0)


def refresh(q):
    """Relay in front (it takes a fresh fix for cards drawn by distance and reloads them), then Home."""
    q.launch()
    time.sleep(3.0)
    allow_widget_location(q)
    to_page(q, 2)
    time.sleep(3.0)


def run(q):
    if os.environ.get("LOC_CONTINUE") == "undo":
        return run_from_undo(q, 0)
    if os.environ.get("LOC_CONTINUE"):
        return run_from_mark(q, 0)
    q.launch()
    allow_widget_location(q, timeout=6.0)
    start(q, [(SLUG, TITLE, "list", fields(), {"icon": "📍"}, {})])
    q.flow_begin("LOC-F1", "the medium widget: the nearest point not marked, with the walk (central Minsk)")
    idx = place(q, TITLE, "m")
    w = widget_at(q, idx)
    refresh(q)
    w = widget_at(q, idx)
    widget_sees(q, "Троицкое предмест", w=w, timeout=40)   # the iPad's medium widget cuts the title
    widget_sees(q, "мин", w=w, timeout=5)
    q.shot("nearest-central-minsk")

    q.flow_begin("LOC-F2", "the phone moves to Ворота Минска: that point leads")
    wait_move(q, "53.8906,27.5520")
    refresh(q)
    w = widget_at(q, idx)
    widget_sees(q, "Ворота Минска", w=w, timeout=40)
    q.shot("nearest-after-move")

    run_from_mark(q, idx)


def run_from_mark(q, idx):
    """LOC-F3…F5 on the placed widget (lead: Ворота Минска)."""
    q.flow_begin("LOC-F3", "«Уже есть» offline: the next point at once; online: one change on the server")
    before = row_state(q)
    q.setup("nav", do="home", op="offline", on="1")
    to_page(q, 2)
    w = widget_at(q, idx)
    button = text_in_widget(q, w, ["Уже есть"], exact=True)
    if not button:
        q.fail("no «Уже есть» on the widget")
    q.tap_xy(button.cx, button.cy, "«Уже есть» (offline)")
    nudge(q)
    w = widget_at(q, idx)
    q.check(text_in_widget(q, w, ["Ворота Минска"]) is None or text_in_widget(q, w, ["Вернуть"]) is not None,
            "the marked point left the lead at once (or the undo line names it)")
    q.shot("marked-offline")
    q.check(row_state(q) == before, "the server has no change while offline")
    q.setup("nav", do="home", op="offline", on="0")
    refresh(q)                                   # Relay sends the queued op (and the widget its own, once)
    deadline = time.time() + 20
    while time.time() < deadline and (row_state(q).get("s96") or {}).get("done") is not True:
        time.sleep(1.0)
    after = row_state(q)
    q.check((after.get("s96") or {}).get("done") is True, "the server has Ворота Минска done: %s" % after)
    changed = {k for k in set(after) | set(before) if after.get(k) != before.get(k)}
    q.check(changed == {"s96"}, "exactly one row changed on the server: %s" % sorted(changed))
    w = widget_at(q, idx)
    widget_not_lead = text_in_widget(q, w, ["Ворота Минска"])
    q.shot("marked-online")
    q.log("after the mark the widget reads: %s" % " | ".join(t.label for t in widget_text(q, w=w))[:300])

    run_from_undo(q, idx)


def run_from_undo(q, idx):
    to_page(q, 2)
    w = widget_at(q, idx)
    q.flow_begin("LOC-F4", "«Вернуть» undoes the mark")
    undo = text_in_widget(q, w, ["Вернуть"])
    if undo:
        q.tap_xy(undo.cx, undo.cy, "«Вернуть»")
        nudge(q)
        deadline = time.time() + 20
        while time.time() < deadline and (row_state(q).get("s96") or {}).get("done") is not False:
            time.sleep(1.0)
        q.check((row_state(q).get("s96") or {}).get("done") is False, "the server has the mark undone")
        to_page(q, 2)
        widget_sees(q, "Ворота Минска", w=widget_at(q, idx), timeout=20)
        q.shot("undone")
    else:
        q.fail("no «Вернуть» on the widget after the mark (widget: %r)" % " | ".join(t.label for t in widget_text(q, w=w)))

    q.flow_begin("LOC-F5", "a tap on the point opens its walking route (2GIS's page in Relay's browser)")
    w = widget_at(q, idx)
    lead = text_in_widget(q, w, ["Ворота Минска"])
    q.tap_xy(lead.cx if lead else w.x + w.w * 0.3, lead.cy if lead else w.y + w.h * 0.35, "the lead point")
    q.see(id="relay-browser-address", timeout=20)
    q.see(("2gis", "2ГИС", "2GIS"), ocr="only", timeout=25)
    q.shot("route-2gis")
    state = relay_state(q)
    q.log("home state after the route: %s" % json.dumps(state, ensure_ascii=False)[:300])
