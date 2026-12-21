"""Android: a Relay App opened from the Apps drawer draws at the page's own scale (CSS px = dp), as on iOS.

Found by black-box QA on rc-4 (f545982894, APK a41336750, lane rc2-android): every app opened from the drawer — the
«Печати» copy (LOC-F10/F11) and the neutral card fixture alike — drew at about four times its size: a 13 px heading
~41 dp tall, the 40 px counter ~150 dp, the page cut at the right edge and everything below the first panel off
screen, in the card and after ⤢ (full screen) too. Relay's browser draws ordinary pages at the right size on the same
emulator (font scale 1.0, density 420), and the drawer's tiles of the same apps are right: only the app view is wrong.
So on Android no app can be used (the stamps app's «Обновить гео», its list and marks are off screen).

Flow: the bot publishes an app (SEED: the card fixture, tools/relay_qa/fixtures/apps-hang/card) → the person opens
the Apps drawer → taps the app's tile → the card shows the app → still true: its first panel reads whole (heading,
counter, the one-line caption «тап по числу прибавляет один») and the second panel «Строки» is on screen.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import ensure_login  # noqa: E402

META = {
    "id": "android/apps-card-scale",
    "title": "Android: an app opened from the Apps drawer draws at its own scale, not ~4× (whole first panel, second panel on screen)",
    "spec": "docs/relay-location-widgets.md",
    "flows": ["LOC-F10"],
    "tags": ["android", "apps", "hub", "regression"],
    "platforms": ["android"],
    "bugs": ["HUB-026"],
}

FIXTURE = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "fixtures", "apps-hang", "card")
TILE = "Карточка"


def files():
    out = {}
    for name in sorted(os.listdir(FIXTURE)):
        with open(os.path.join(FIXTURE, name), encoding="utf-8") as f:
            out[name] = f.read()
    return out


def run(q):
    q.seed("app_push", slug="qa-card-drag", name="Карточка QA", files=files(), icon="🧪")
    q.seed("wait", seconds=3.0)
    ensure_login(q)
    q.flow_begin("LOC-F10", "an app from the Apps drawer draws at its own scale")
    q.tap(("Приложения", "Apps"), type="Button", timeout=10)   # the label carries the new-apps count after a comma
    time.sleep(3)
    for _ in range(4):
        if q.find(TILE, ocr="only"):
            break
        q.swipe("up", distance=0.35)
        time.sleep(1.0)
    q.shot("drawer-with-app")
    q.tap_text(TILE)
    time.sleep(4)
    q.shot("app-card")
    heading = [e for e in q.find(("КАРТОЧКА", "Карточка QA"), ocr="only")]
    q.log("heading by OCR: %r" % heading)
    q.check(bool(q.find("прибавляет один", ocr="only")), "the caption «тап по числу прибавляет один» reads whole on one "
                                                         "line (at ~4× only «тап по ч» is on screen)")
    q.check(bool(q.find("Строки", ocr="only")) or bool(q.find("СТРОКИ", ocr="only")),
            "the second panel «Строки» is on screen under the first")
    q.check(all(e.h < 24 for e in heading), "the 13 px heading is under 24 dp tall (it is %s)" % [round(e.h) for e in heading])
    q.back()
    time.sleep(1.5)
