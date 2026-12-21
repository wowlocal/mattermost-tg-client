"""Regression: a widget that changes with time alone shows the same moment in the Apps drawer as now.

Owner 2026-12-21: the single-hand watch «Однострелочные» read 19:05 in the drawer at 21:00 while the same widget
opened read 21:00. A picture was stale only on a new head or new data, which a clock never gets, and the drawer took
the tab's picture from hours before. Seed: the dev bot publishes «QA Часы», a widget-only app whose one widget (not
interactive) shows the device's time HH:MM. The person opens the drawer, closes it, waits past the picture's age
limit and the next minute, and opens it again: the tile must read the current minute.
"""
import time

META = {
    "id": "apps/drawer-clock-matches-card",
    "title": "Drawer: a clock widget's tile reads the current minute",
    "spec": "docs/relay-apps-drawer.md",
    "flows": [],
    "tags": ["hub", "apps", "drawer", "regression"],
    "bugs": ["APPS-CLOCK-STALE"],
    "surfaces": ["relay-tabbar-accessory"],
}

CLOCK = """<!doctype html>
<html><head><style>
  body { font: 15px -apple-system, system-ui; height: 100vh; margin: 0; display: flex; flex-direction: column;
         align-items: center; justify-content: center; gap: 4px; }
  .label { color: var(--relay-secondary); font-size: 13px; font-weight: 600; letter-spacing: 1px; }
  .time { font-size: 44px; font-weight: 700; font-variant-numeric: tabular-nums; }
</style></head>
<body><div class="label">QA CLOCK</div><div class="time" id="t">--:--</div>
<script>
  const el = document.getElementById('t');
  const pad = (n) => (n < 10 ? '0' : '') + n;
  const tick = () => { const d = new Date(); el.textContent = 'T' + pad(d.getHours()) + ':' + pad(d.getMinutes()); };
  tick(); setInterval(tick, 1000);
</script></body></html>
"""
MANIFEST = '{"page": false, "widgets": [{"id": "clock", "name": "QA Clock", "entry": "clock.html", "sizes": ["m"], "default": "m"}]}'


def clock_text(q):
    for t in q.d.texts():
        label = (t.label or "").replace(" ", "")
        if label.startswith("T") and len(label) >= 6 and label[1:3].isdigit() and label[3] == ":" and label[4:6].isdigit():
            return label[1:6]
    return None


def open_drawer_and_read(q):
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    seen = None
    time.sleep(2.0)
    for attempt in range(10):
        seen = clock_text(q)
        if seen:
            # Once on screen, the settled drawer's live page replaces the picture: read again after it settles.
            time.sleep(3.0)
            return clock_text(q) or seen
        q.swipe("up", distance=0.3)
        time.sleep(1.2)
    return seen


def minutes(hhmm):
    return int(hhmm[:2]) * 60 + int(hhmm[3:5])


def run(q):
    q.seed("app_push", slug="qa-clock", name="QA Часы", files={"relay.json": MANIFEST, "clock.html": CLOCK}, icon="🕰")
    q.seed("wait", seconds=4.0)
    first = open_drawer_and_read(q)
    q.check(first is not None, "the clock widget's time is not in the drawer")
    q.shot("drawer-first")
    q.swipe("down", at=(0.5, 0.11), distance=0.7)
    time.sleep(1.5)
    q.step("past the picture's age limit (120 s) and the next minute")
    time.sleep(135)
    # Another real input so the app is in use meanwhile is not needed: the drawer opens again.
    second = open_drawer_and_read(q)
    now = time.localtime()
    expected = now.tm_hour * 60 + now.tm_min
    q.shot("drawer-again")
    q.check(second is not None, "the clock widget's time is not in the drawer the second time")
    q.log("drawer read %s, then %s; device minute now %02d:%02d" % (first, second, now.tm_hour, now.tm_min))
    q.check(second is not None and abs(minutes(second) - expected) <= 1,
            "the drawer's clock tile reads %s at %02d:%02d (a picture from an earlier moment)" % (second, now.tm_hour, now.tm_min))
    q.swipe("down", at=(0.5, 0.11), distance=0.7)
