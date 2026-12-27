"""A widget's tile in the Apps drawer shows what its app stored after the person used the app's card.

QA 2026-12-22 (rc-4 ff094a1635): Tap Counter's tile read 4, the card opened from it was tapped to 5 and closed: the
tile kept 4 until the drawer was closed and opened again. The Apps tab refreshes the widget when its app closes
(docs/relay-agent-browser.md: «When the person closes the app (it may have changed its storage) … onRefresh runs»);
the drawer's live tile did not (docs/relay-apps-drawer.md: a tile shows the same moment as the widget opened).
"""
import re
import time

META = {
    "id": "apps/drawer-tile-after-card",
    "title": "Drawer: after the app's card changed its data, the closed card leaves a tile with the new value",
    "spec": "docs/relay-apps-drawer.md",
    "flows": [],
    "tags": ["hub", "apps", "drawer", "regression"],
    "bugs": ["APPS-002"],
    "surfaces": ["relay-tabbar-accessory"],
    "run_on": {"size": ["default", "small", "large"]},
}

APP = "drawer-tap-counter-6"


def drawer_state(q):
    return ((q.setup("nav", do="state").get("extra") or {}).get("drawer")) or {}


def tile(q):
    return next((t for t in drawer_state(q).get("tiles", [])
                 if t.get("key", "").startswith("widget:" + APP)), None)


def number(q, x, y, w, h):
    found = [t.label.strip() for t in q.d.texts_in(x, y, w, h) if re.fullmatch(r"\d+", t.label.strip())]
    return int(found[0]) if found else None


def tile_number(q, f):
    return number(q, f[0], f[1] + 40, f[2], f[3] * 0.4)


def run(q):
    q.seed("drawer_apps")
    q.seed("wait", seconds=3.0)
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    q.swipe("up", distance=0.35)
    f = None
    for _ in range(8):
        time.sleep(1.5)
        t = tile(q)
        f = t and t.get("frame")
        if f and f[1] > 170 and f[1] + f[3] < q.screen_h - 90:
            break
        q.swipe("up", distance=0.2)
    q.check(bool(f), "the Tap Counter 6 tile is not on screen")
    time.sleep(4.0)                      # its live page is up
    q.step("The tile's own +1 until its number has two digits (a lone digit is not read off the screen); then its card")
    before = None
    for _ in range(14):
        q.tap_xy(f[0] + f[2] / 2, f[1] + f[3] * 0.74, "the tile's +1 (a web button in the widget)")
        time.sleep(0.6)
        before = tile_number(q, f)
        if before is not None and before >= 10:
            break
    q.check(before is not None, "no number on the tile")
    q.tap_xy(f[0] + f[2] / 2, f[1] + f[3] * 0.45, "the tile outside its button: opens the card")
    q.see("Tap Counter 6", ocr="only", timeout=6)
    time.sleep(1.5)
    q.tap_text("+1", below=q.screen_h * 0.45)
    time.sleep(1.0)
    q.shot("card-plus-one")
    q.tap_xy(q.screen_w / 2, 150, "outside the card: closes it")
    time.sleep(4.0)
    q.shot("tile-after-card")
    after = tile_number(q, f)
    q.check(after == before + 1, "the card counted to %d, its tile still reads %s" % (before + 1, after))
