"""LOC-F6 (docs/relay-location-widgets.md): location never asked → the list widget says «Нажмите, чтобы разрешить
геопозицию» and lists the points in the bot's order (no distances) → a tap opens Relay, which shows the system prompt →
allowed: the widget sorts by distance → still true: nothing else asks.

Set-up outside the scenario (Mojo, the lane's simulator), as the runner has no location or privacy op: the scenario
prints `PRIVACY reset location` and waits; the watcher (~/relay-builds/rc4-qa/locwatch2.sh) runs
`simctl privacy <udid> reset location org.relaychat.Relay`; the location is central Minsk (53.9023,27.5619)."""
import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "home-widgets"))
from _hw_common import place, start, to_page, widget_at, widget_sees, widget_text  # noqa: E402

META = {
    "id": "location/home-list-no-permission",
    "title": "No location permission: the list widget asks for it, a tap brings the system prompt, then it sorts",
    "spec": "docs/relay-location-widgets.md",
    "flows": ["LOC-F6"],
    "tags": ["home-widgets", "location"],
    "bugs": [],
}

FIXTURE = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "fixtures", "location", "stamps-rows.json")
SLUG = "qa-stamps-noperm"
TITLE = "Печати: доступ"
ALLOW_TEXT = ("разрешить геопозицию", "allow location")
OS_PROMPT = ("использовать вашу геопозицию", "использовать Вашу геопозицию", "to use your location")
WHILE_USING = ("При использовании приложения", "Allow While Using App", "Allow While Using the App",
               "Разрешить при использовании")
LEAD = "Троицкое предмест"


def fields():
    with open(FIXTURE, encoding="utf-8") as f:
        rows = json.load(f)
    for r in rows:
        r["link"] = {"url": "https://2gis.by/directions/points/%%7C%.6f%%2C%.6f" % (r["lon"], r["lat"]), "open": "app"}
    return rows, {"rows": rows, "bind": {"sort": "distance", "filter": {"done": False}, "show": ["walk"]},
                  "action": {"type": "toggle", "key": "done", "label": "Уже есть"}}


def prompts(q):
    return q.find(OS_PROMPT + ("Разрешить виджетам", "Allow widgets"), ocr="only")


def answer_widget_prompt(q, tries):
    """iOS's own second prompt, for widgets, once (NSWidgetWantsLocation): «Разрешить». True when it was up."""
    for _ in range(tries):
        hit = [t for t in q.find(("Разрешить", "Allow"), ocr="only") if t.label.strip() in ("Разрешить", "Allow")]
        if q.find(("Разрешить виджетам", "Allow widgets", "widgets from"), ocr="only") and hit:
            b = max(hit, key=lambda e: e.cy)
            q.tap_xy(b.cx, b.cy, "the OS prompt's «Разрешить» (widgets' location)")
            time.sleep(1.5)
            return True
        time.sleep(1.0)
    return False


def run(q):
    rows, f = fields()
    q.log("PRIVACY reset location: waiting for the app's location permission to be reset (outside the runner)")
    time.sleep(30.0)
    start(q, [(SLUG, TITLE, "list", f, {"icon": "📍"}, {})])
    if prompts(q):
        q.fail("a location prompt showed at launch, before anything asked for the location")
    q.flow_begin("LOC-F6", "never asked: the widget asks for the location and keeps the bot's order")
    idx = place(q, TITLE, "m")
    to_page(q, 2)
    time.sleep(3.0)
    w = widget_at(q, idx)
    widget_sees(q, "геопозици", w=w, timeout=40)
    text = " | ".join(t.label for t in widget_text(q, w=w))
    q.log("the widget without permission reads: %s" % text[:300])
    q.check(any(a in text.lower() for a in ALLOW_TEXT), "the widget says to allow the location: %r" % text[:200])
    listed = rows[0]["label"].split()[-1] in text      # checked last: the rest of the flow is proven either way
    q.shot("widget-needs-location")

    q.step("Tap the widget's prompt line: Relay opens and the system asks")
    hint = [t for t in widget_text(q, w=w) if any(a in t.label.lower() for a in ALLOW_TEXT)]
    target = hint[0] if hint else None
    q.tap_xy(target.cx if target else w.x + w.w * 0.5, target.cy if target else w.y + w.h * 0.85,
             "the widget's «Нажмите, чтобы разрешить геопозицию»")
    deadline = time.time() + 25
    asked = False
    while time.time() < deadline:
        # On the iPad the alert breaks its question in the middle of the phrase: its own button tells it too.
        if q.find(OS_PROMPT, ocr="only") or q.find(WHILE_USING, ocr="only"):
            asked = True
            break
        time.sleep(1.0)
    q.shot("os-location-prompt")
    q.check(asked, "the system's location prompt showed after the tap")
    if asked:
        q.tap_text(WHILE_USING)
        time.sleep(2.0)
    answered = answer_widget_prompt(q, 4)

    q.step("Allowed: the widget sorts by distance; nothing else asks")
    q.launch()
    time.sleep(4.0)
    if not answered and answer_widget_prompt(q, 3):   # iOS may keep its one widgets' question for the next launch
        q.launch()
        time.sleep(4.0)
    q.check(not prompts(q), "no other location prompt after allowing")
    to_page(q, 2)
    time.sleep(3.0)
    w = widget_at(q, idx)
    widget_sees(q, LEAD, w=w, timeout=40)
    widget_sees(q, "мин", w=w, timeout=10)
    q.shot("widget-sorted-after-allow")
    q.check(listed, "without the location the widget listed the points in the bot's order (spec LOC-F6), first %s: %r"
            % (rows[0]["label"], text[:200]))
