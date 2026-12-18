"""HOME-F3 (accessory families) and HOME-F14 (lock screen, the simulator's half): the person customises the Lock Screen
(long-press → Customize → Add Widgets → Relay → rectangular and circular), chooses «Посылка DHL» for the rectangular
one, Done → the Lock Screen shows the title, 📦, the step and the stamp; nothing clipped mid-glyph. HOME-F14's
redaction while locked needs a passcode and Face ID: device only (review blocker 1), not tested here."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, press, start  # noqa: E402

META = {
    "id": "home-widgets/lock-screen",
    "title": "Lock Screen: Relay's rectangular and circular widgets added and configured; the card shows",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F3", "HOME-F14"],
    "tags": ["home-widgets"],
    "run_on": {"device": ["hw", "rc2", "rc-fresh", "rc3-full"]},
}


def lock_screen(q):
    q.d.op("button", name="lock")
    time.sleep(2.0)
    q.d.op("button", name="lock")             # wake: the Lock Screen (no passcode on the simulator)
    q.real_inputs += 2
    q.log("LOCK, WAKE")
    time.sleep(2.0)


def run(q):
    start(q, [("parcel", "Посылка DHL", "progress", PARCEL, "📦")], clear_widgets=False)
    q.flow_begin("HOME-F3", "the Lock Screen's accessory families")
    q.screen()
    lock_screen(q)
    press(q, q.screen_w * 0.5, q.screen_h * 0.6, "the Lock Screen", hold=1.8)
    time.sleep(2.0)
    q.tap(id="posterboard-customize-button", timeout=8)
    time.sleep(2.5)
    chooser = q.find(("Lock Screen", "Экран блокировки"), ocr="only")
    if chooser:
        q.tap_xy(chooser[0].cx, chooser[0].cy - 120, "the Lock Screen half of Customize")
        time.sleep(2.0)
    if q.find("OK", exact=True, type="Button"):
        q.tap("OK", exact=True, type="Button")
    q.tap_text(("ADD WIDGETS", "Add Widgets", "Добавить виджеты"), timeout=8)
    time.sleep(2.0)
    rows = [e for e in q.wait_for("Relay", exact=True, type="Button", timeout=5) if not e.id]
    if not rows:
        q.swipe("up", at=(0.5, 0.8), distance=0.3)
        rows = [e for e in q.wait_for("Relay", exact=True, type="Button", timeout=5) if not e.id]
    q.check(bool(rows), "the Lock Screen gallery lists Relay")
    q.tap_xy(rows[0].cx, rows[0].cy, "the gallery's Relay row")
    time.sleep(2.0)
    names = {"Rectangular": ("Rectangular", "Прямоугольн"), "Circular": ("Circular", "Кругл")}  # iOS 27 in Russian
    fams = {f: [e for e in q.find("Relay, ", type="Button") if any(n in (e.value or "") for n in names[f])] for f in names}
    q.check(all(fams.values()), "Relay offers rectangular and circular: %s" % {k: len(v) for k, v in fams.items()})
    q.shot("lock-gallery")
    for f in names:
        e = fams[f][0]
        q.tap_xy(e.cx, e.cy, "Relay %s" % f)
        time.sleep(1.5)
    q.tap(("Close", "Закрыть"), exact=True, type="Button", timeout=5)
    time.sleep(1.5)
    placed = sorted([e for e in q.find("Relay", exact=True) if "idget" in (e.value or "") or "иджет" in (e.value or "")], key=lambda e: -e.w)
    q.check(len(placed) >= 2, "two Relay widgets on the Lock Screen being edited (%d)" % len(placed))
    q.shot("lock-unconfigured")
    q.step("Configure the rectangular one: «Посылка DHL»")
    q.tap_xy(placed[0].cx, placed[0].cy, "the rectangular Relay widget")
    time.sleep(2.0)
    choose = q.find(("Выберите виджет", "Choose"), ocr="only")
    q.check(bool(choose), "its Edit Widget sheet opened")
    q.tap_xy(choose[0].cx, choose[0].cy, "the «Виджет» parameter")
    time.sleep(1.8)
    pick = q.find("Посылка DHL", ocr="only")
    q.check(bool(pick), "the picker lists «Посылка DHL»")
    q.tap_xy(pick[0].cx, pick[0].cy, "«Посылка DHL»")
    time.sleep(1.5)
    q.tap_xy(q.screen_w * 0.5, q.screen_h * 0.15, "outside the sheet")
    time.sleep(1.5)
    q.tap_text(("Done", "Готово"), exact=True, timeout=5)
    time.sleep(2.5)
    if q.find(id="posterboard-customize-button"):
        q.tap_xy(q.screen_w * 0.5, q.screen_h * 0.45, "the current Lock Screen (leave the gallery)")
        time.sleep(2.0)
    q.flow_begin("HOME-F14", "the Lock Screen shows the card (simulator: no passcode, nothing to redact)")
    texts = " | ".join(t.label for t in q.d.texts())
    q.shot("lock-screen")
    q.check("Посылка" in texts, "the rectangular widget shows the title: %r" % texts[:300])
    q.check("В пути" in texts or "67" in texts, "and the step or percent: %r" % texts[:300])
    q.home()
