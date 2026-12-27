"""HOME-F6 — scoreboard: «Пиклбол» «Мы 0 : 0 Они» on the medium widget → «+» under «Мы» three times quickly → 3 : 0
on the widget at once, Relay not opened → the server has 3 : 0 within 2 s of the last tap (the bot's list) → offline
(the extension's DEBUG offline flag, review 2) → «+» under «Они» → 3 : 1 on the widget → online → the server has
3 : 1 → «−» under «Они» twice → 0, never below."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import controls, frontmost_is_relay, place, start, to_page, wait_scores, wait_server_scores, \
    widget_at  # noqa: E402

META = {
    "id": "home-widgets/scoreboard",
    "title": "Scoreboard ± on the widget: instant, on the server, offline queue, never below 0",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F6"],
    "tags": ["home-widgets", "smoke"],
    "bugs": ["HOME-008"],
    "surfaces": ["relay-home-score-", "relay-home-refresh"],
    "run_on": {"size": ["large", "small"]},
    "wants": ["net"],       # the offline part runs only on a lane behind the conditioner
}

SIDES = {"sides": [{"name": "Мы", "score": 0}, {"name": "Они", "score": 0}], "caption": "Сет 1"}


def run(q):
    start(q, [("pickleball", "Пиклбол", "scoreboard", SIDES, "🏓")])
    q.flow_begin("HOME-F6", "the scoreboard on a medium widget")
    place(q, "Пиклбол", "m")
    w = widget_at(q, 0)
    els = controls(q, w)
    wait_scores(q, (0, 0), w=w)
    q.shot("scoreboard-0-0")

    q.step("«+» under «Мы» three times quickly")
    for _ in range(3):
        q.widget_tap(w, id="relay-home-score-plus-0", settle=0.15, els=els)
    last_tap = time.time()
    wait_server_scores(q, "pickleball", (3, 0), timeout=8)
    took = time.time() - last_tap
    q.check(took <= 2.5, "the server has 3 : 0 %.1f s after the last tap (spec: within 2 s)" % took)
    q.check(not frontmost_is_relay(q), "Relay did not open (the taps run in the widget)")
    wait_scores(q, (3, 0), timeout=4, w=w)
    q.shot("scoreboard-3-0")

    q.step("«−» under «Мы»: 3 → 2, then «+» back to 3")
    q.widget_tap(w, id="relay-home-score-minus-0", settle=1.0, els=els)
    wait_scores(q, (2, 0), timeout=5, w=w)
    wait_server_scores(q, "pickleball", (2, 0), timeout=8)
    q.widget_tap(w, id="relay-home-score-plus-0", settle=1.0, els=els)
    wait_server_scores(q, "pickleball", (3, 0), timeout=8)

    q.step("«−» under «Они» at 0: stays 0")
    q.widget_tap(w, id="relay-home-score-minus-1", settle=1.0, els=els)
    wait_scores(q, (3, 0), timeout=5, w=w)
    wait_server_scores(q, "pickleball", (3, 0), timeout=8)
    q.step("↻ fetches the server copy: still 3 : 0")
    q.widget_tap(w, id="relay-home-refresh", settle=2.0, els=els)
    q.check(not frontmost_is_relay(q), "↻ on a bot-fed card runs in the widget (no Relay launch)")
    wait_scores(q, (3, 0), timeout=5, w=w)
    q.shot("scoreboard-minus-at-zero")

    if not q.can("net"):
        q.not_covered("offline", "the lane's account is not behind the network conditioner (no net_port)")
        return
    q.step("Offline (the network conditioner: Relay and its widget lose the server), then «+» under «Они»")
    q.net("offline")
    w = widget_at(q, 0)
    q.widget_tap(w, id="relay-home-score-plus-1", els=els)
    wait_scores(q, (3, 1), timeout=5, w=w)
    time.sleep(3)
    wait_server_scores(q, "pickleball", (3, 0), timeout=2)
    q.shot("scoreboard-offline-3-1")
    q.step("Online again: the queued tap reaches the server (the next foreground drains the queue)")
    q.net("pass")
    q.launch()
    wait_server_scores(q, "pickleball", (3, 1), timeout=30)
    to_page(q, 2)
    w = widget_at(q, 0)
    wait_scores(q, (3, 1), w=w)
    q.shot("scoreboard-end")
    q.covered("offline")
