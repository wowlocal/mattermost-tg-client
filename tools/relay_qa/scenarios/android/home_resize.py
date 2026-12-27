"""HOME-A3 (Android) — sizes by resizing: the placed «Посылка DHL» widget is resized smaller with the launcher's handles →
the layout changes bucket (the step list goes, the title and step stay, nothing clipped) → back to large → the steps
return. RemoteViews per size (appWidgetOptions), spec «Implementation map (Android)»."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _home_android import PARCEL, home, open_chat, pin_from_chat, reset, widgets  # noqa: E402

META = {
    "id": "android/home-resize",
    "title": "Android: resizing the widget switches its layout; nothing clipped",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-A3"],
    "tags": ["home-widgets", "android"],
    "platforms": ["android"],
}


def drag(q, x1, y1, x2, y2, why):
    q.d.op("swipe", x1=x1, y1=y1, x2=x2, y2=y2, duration=1.2)
    q.real_inputs += 1
    q.log("DRAG %.0f,%.0f → %.0f,%.0f (%s)" % (x1, y1, x2, y2, why))
    time.sleep(1.5)


def run(q):
    reset(q)
    q.seed("home_post", slug="parcel", title="Посылка DHL", template="progress", fields=PARCEL, visual="📦")
    home(q)
    if not q.find("Посылка DHL", id="relay_home_title"):
        open_chat(q)
        pin_from_chat(q)
        home(q)
    frame = [f for f in q.find(id="relay_home_frame")
             if any(t.cy > f.y and t.cy < f.y + f.h for t in q.find("Посылка DHL", id="relay_home_title"))][0]
    q.flow_begin("HOME-A3", "large: the step list shows")
    q.see(id="relay_home_steps")
    q.shot("large")
    q.step("Resize: drag the right handle in to half the width")
    q.long_press("Посылка DHL", id="relay_home_title")
    time.sleep(1.0)
    drag(q, frame.x + frame.w + 2, frame.cy, frame.x + frame.w * 0.45, frame.cy, "the right resize handle")
    home(q)
    small = [f for f in q.find(id="relay_home_frame") if abs(f.y - frame.y) < 30]
    q.check(small and small[0].w < frame.w - 60, "the widget is narrower (%s → %s)" % (frame.w, small and small[0].w))
    q.see("Посылка DHL", id="relay_home_title")
    q.see("В пути")
    q.not_see(id="relay_home_steps", timeout=2)
    q.shot("smaller")
    q.step("Resize back")
    q.long_press("Посылка DHL", id="relay_home_title")
    time.sleep(1.0)
    f2 = small[0]
    drag(q, f2.x + f2.w + 2, f2.cy, frame.x + frame.w + 4, f2.cy, "the right resize handle")
    home(q)
    q.see(id="relay_home_steps", timeout=8)
