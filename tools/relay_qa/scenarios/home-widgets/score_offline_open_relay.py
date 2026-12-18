"""A scoreboard tap made offline survives opening Relay while still offline (HOME-F6's queue, review 2: «every perform,
timeline and app foreground drains it» — draining must not drop what it cannot send).

Found 2026-12-15 on rc-2 8c72977c07 (HOME-008): offline, «+» under «Они» shows 0 : 1 on the widget; opening Relay
(still offline) and going Home shows 0 : 0, and the tap never reaches the server once online. Without opening Relay the
same tap is sent by the next ↻ once online."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import controls, place, start, to_page, wait_scores, wait_server_scores, widget_at  # noqa: E402

META = {
    "id": "home-widgets/score-offline-open-relay",
    "title": "An offline scoreboard tap survives opening Relay offline and reaches the server online",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F6"],
    "tags": ["home-widgets", "regression"],
    "bugs": ["HOME-008"],
    "surfaces": ["relay-home-score-"],
    "run_on": {"device": ["hw", "rc3-full"]},
}

SIDES = {"sides": [{"name": "Мы", "score": 0}, {"name": "Они", "score": 0}]}


def run(q):
    start(q, [("pickleball", "Пиклбол", "scoreboard", SIDES, "🏓")])
    place(q, "Пиклбол", "m")
    w = widget_at(q, 0)
    els = controls(q, w)
    wait_scores(q, (0, 0), w=w)
    q.flow_begin("HOME-F6", "offline: «+» under «Они», then open Relay")
    q.net("offline")
    q.widget_tap(w, id="relay-home-score-plus-1", els=els)
    wait_scores(q, (0, 1), timeout=5, w=w)
    q.launch()
    time.sleep(4)
    to_page(q, 2)
    q.shot("after-opening-relay-offline")
    wait_scores(q, (0, 1), timeout=8, w=widget_at(q, 0))
    q.step("Online, open Relay: the tap reaches the server")
    q.net("pass")
    q.launch()
    wait_server_scores(q, "pickleball", (0, 1), timeout=30)
