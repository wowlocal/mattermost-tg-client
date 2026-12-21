"""Relay Apps get the device location (docs/relay-location-widgets.md, LOC-F10/F11): an app written for the web
(`navigator.geolocation.getCurrentPosition`) works unchanged. The fixture is a copy of the «Печати» app a live agent
made (99 stamp points of «Пашпарт вандроўніка»), which did nothing on rc-3 («Обновить гео»: no prompt, no error).

Set-up outside the scenario (Mojo, the lane's simulator): `simctl location <udid> set 53.9023,27.5619` (central
Minsk, Oktyabrskaya square); for the prompt flow `simctl privacy <udid> reset location org.relaychat.Relay` first.
"""
import os
import time

META = {
    "id": "location/apps-geolocation",
    "title": "An app's navigator.geolocation works: the nearest stamp from central Minsk, «Обновить гео» updates it",
    "spec": "docs/relay-location-widgets.md",
    "flows": ["LOC-F10", "LOC-F11"],
    "tags": ["apps", "location"],
    "bugs": [],
}

FIXTURE = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "fixtures", "location", "stamps")
NEAREST = "Троицкое предместье"     # 960 m from 53.9023,27.5619 (points.js, straight line)
# OCR reads one line at a time and the first card's title wraps on an iPhone («…Троицкое / предместье»): look for
# the title's first word with the distance the app prints for it, not the whole name.
NEAREST_SEEN = "Троицкое"
NEAREST_DISTANCE = "960 м"
ALLOW = ("Allow While Using App", "Allow While Using the App", "При использовании приложения", "Разрешить при использовании")


def files():
    out = {}
    for name in sorted(os.listdir(FIXTURE)):
        with open(os.path.join(FIXTURE, name), encoding="utf-8") as f:
            out[name] = f.read()
    return out


def allow_prompt(q, timeout=8.0):
    """The OS location prompt (SpringBoard's alert), if it shows: «Allow While Using App»."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        hit = q.find(ALLOW, type="Button") or q.find(ALLOW, ocr="only")
        if hit:
            q.shot("os-location-prompt")
            q.tap_xy(hit[0].cx, hit[0].cy, "the OS prompt's «Allow While Using App»")
            return True
        time.sleep(0.8)
    return False


def run(q):
    app = q.seed("app_push", slug="qa-stamps", name="Печати", files=files(), icon="📍")["app"]
    q.seed("wait", seconds=3.0)
    q.launch()
    q.flow_begin("LOC-F10", "open the app: the OS prompt once, then the nearest stamp from central Minsk")
    # The app has no icon (relay.json show_icon false) and the lane's account has a dozen apps: open it directly
    # (setup), as its widget tile's tap does.
    for attempt in range(4):
        q.setup("nav", do="open-app", app=app)
        if q.wait_for(id="relay-app-webview", timeout=6) or allow_prompt(q, timeout=1.0):
            break
        q.log("the app is not on the device yet (its sync): once more")
        time.sleep(4.0)
    asked = allow_prompt(q, timeout=10.0) or bool(q.find(id="relay-app-webview")) and allow_prompt(q, timeout=6.0)
    # The runner's `prepare` grants the location before a run, so the prompt shows only on a lane reset by hand
    # (`simctl privacy … reset location`); the prompt flow is checked that way (LOC-F10 evidence).
    q.log("OS location prompt %s" % ("shown and allowed" if asked else "not shown (already granted)"))
    q.see(NEAREST_SEEN, ocr="only", timeout=25)
    q.see(NEAREST_DISTANCE, ocr="only", timeout=5)
    q.check(not q.find(("нет доступа к геолокации", "Не удалось получить геолокацию", "не разрешён"), ocr="only"),
            "no geolocation error on the page")
    q.shot("app-nearest-central-minsk")
    q.flow_begin("LOC-F11", "«Обновить гео» asks again and answers (no hang)")
    q.tap_text(("Обновить гео",), timeout=8)
    time.sleep(3.0)
    q.check(not q.find(("Запрашиваю GPS",), ocr="only"), "the request answered within 3 s (no «Запрашиваю GPS…» left)")
    q.see(NEAREST_SEEN, ocr="only", timeout=10)
    q.see(NEAREST_DISTANCE, ocr="only", timeout=5)
    q.shot("app-after-refresh")
