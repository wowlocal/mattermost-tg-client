"""HOME-A6 (Android) — scoreboard: «+» under «Мы» three times quickly → 3 : 0 on the widget without opening Relay →
the server has 3 : 0 → «−» at 0 stays 0."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _home_android import home, reset, widgets  # noqa: E402

META = {
    "id": "android/home-scoreboard",
    "title": "Android: scoreboard ± on the widget, on the server, never below 0",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-A6"],
    "tags": ["home-widgets", "android"],
    "platforms": ["android"],
}


def server_scores(q):
    for w in q.seed("home_person_list").get("widgets", []):
        if w.get("slug") == "pickleball":
            return tuple(int(s.get("score", 0)) for s in w["fields"]["sides"])
    return None


def run(q):
    reset(q)
    q.seed("home_post", slug="pickleball", title="Пиклбол", template="scoreboard",
           fields={"sides": [{"name": "Мы", "score": 0}, {"name": "Они", "score": 0}]})
    home(q)
    q.flow_begin("HOME-A6", "the widget shows the scoreboard (configure it if it shows another card)")
    if not q.find("Пиклбол", id="relay_home_title"):
        t = widgets(q)[0]
        q.long_press(id="relay_home_title")
        time.sleep(1.0)
        q.tap_xy(t.x + t.w - 14, t.y + 178, "the launcher's ✎ (reconfigure) badge")
        q.tap("Пиклбол", timeout=10)
        time.sleep(2)
        home(q)
    q.see("Пиклбол", id="relay_home_title", timeout=10)
    q.check(q.see(id="relay_home_score0").label == "0", "Мы 0")
    q.step("«+» under «Мы» three times quickly")
    for _ in range(3):
        q.tap(id="relay_home_plus0", settle=0.2)
    t0 = time.time()
    while time.time() - t0 < 10 and server_scores(q) != (3, 0):
        time.sleep(0.5)
    q.check(server_scores(q) == (3, 0), "the server has 3 : 0 after %.1f s" % (time.time() - t0))
    q.check(q.find(id="relay_home_score0") and q.find(id="relay_home_score0")[0].label == "3",
            "the widget shows 3 under «Мы»")
    q.check(not q.find(("Чаты", "Chats"), exact=True), "Relay did not open")
    q.shot("score-3-0")
    q.step("«−» under «Они» at 0 stays 0")
    q.tap(id="relay_home_minus1", settle=1.5)
    q.check(q.see(id="relay_home_score1").label == "0", "Они stays 0")
    time.sleep(2)
    q.check(server_scores(q) == (3, 0), "the server stays 3 : 0")
