"""Android: Relay Apps get the device location (docs/relay-location-widgets.md, LOC-A10/A11): the copy of the «Печати»
app (navigator.geolocation, unchanged) shows the nearest stamp in its Apps-drawer tile and in the app, after the
system's own permission dialog. Set-up outside the scenario: `adb -s <serial> emu geo fix 27.5619 53.9023` (central
Minsk)."""
import os
import time

META = {
    "id": "location/android-apps-geolocation",
    "title": "Android: an app's navigator.geolocation works: the nearest stamp from central Minsk",
    "spec": "docs/relay-location-widgets.md",
    "flows": ["LOC-A10", "LOC-A11"],
    "tags": ["android", "apps", "location"],
    "platforms": ["android"],
}

FIXTURE = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "fixtures", "location", "stamps")
NEAREST = "Троицкое"
ALLOW = ("While using the app", "При использовании приложения", "Only this time", "Только в этот раз")


def files():
    out = {}
    for name in sorted(os.listdir(FIXTURE)):
        with open(os.path.join(FIXTURE, name), encoding="utf-8") as f:
            out[name] = f.read()
    return out


def allow(q, timeout=10.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        hit = q.find(ALLOW, ocr="only")
        if hit:
            q.shot("android-permission-dialog")
            q.tap_xy(hit[0].cx, hit[0].cy, "the system dialog's «%s»" % hit[0].label)
            return True
        time.sleep(0.8)
    return False


def run(q):
    q.seed("app_push", slug="qa-stamps", name="Печати", files=files(), icon="📍")
    q.seed("wait", seconds=3.0)
    q.launch()
    time.sleep(5)
    q.flow_begin("LOC-A10", "the Apps drawer: the app's tile asks (the system dialog), then shows the nearest stamp")
    q.screen()
    q.tap(("Приложения", "Apps"), type="Button", timeout=10)
    time.sleep(3)
    asked = allow(q, timeout=6.0)
    for _ in range(6):
        if q.find(("Есть", "2ГИС"), ocr="only"):
            break
        q.swipe("up", distance=0.4)
        time.sleep(1.0)
        asked = asked or allow(q, timeout=2.0)
    q.log("system permission dialog %s" % ("shown and allowed" if asked else "not shown (already granted)"))
    q.see(NEAREST, ocr="only", timeout=25)
    q.shot("android-tile-nearest")
    q.flow_begin("LOC-A11", "the app itself: «Обновить гео» answers with the position")
    tile = q.find(NEAREST, ocr="only")
    q.tap_xy(tile[0].cx, tile[0].cy, "the «Печати» tile")
    time.sleep(4)
    allow(q, timeout=3.0)
    q.see(("по GPS", "Троицкое предместье"), ocr="only", timeout=25)
    q.tap_text(("Обновить гео",), timeout=10)
    time.sleep(3)
    q.check(not q.find(("Запрашиваю GPS", "Не удалось получить", "не разрешён"), ocr="only"), "the request answered, no error")
    q.shot("android-app-after-refresh")
