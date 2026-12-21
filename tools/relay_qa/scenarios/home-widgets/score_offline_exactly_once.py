"""Scoreboard taps made offline count exactly once (selftest 2026-12-21, the owner's phone check moved to the
simulator): with the network off, «+» on the Home Screen widget; network back; open Relay → the count went up by
exactly the taps made (no loss, no double), on the widget and on the server, and stays so after another relaunch.

Three rounds on one medium «Пиклбол» widget:
1. offline, «+» under «Мы» once → online → open Relay: server and widget +1 (1 : 0), and still 1 : 0 after a relaunch;
2. offline, «+» under «Они» twice, Relay killed, «+» once more → online → open Relay: +3 (1 : 3), still after a relaunch;
3. offline, «+» under «Мы», open Relay *while offline*, kill it → online → open Relay: +1 (2 : 3).

«Offline» is the lane's network conditioner (the account's server connection, which the widget extension shares):
Relay and its widget lose the server, as with the phone's network off."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import controls, place, server_scores, start, to_page, wait_scores, wait_server_scores, \
    widget_at  # noqa: E402

META = {
    "id": "home-widgets/score-offline-exactly-once",
    "title": "Offline scoreboard taps reach the server exactly once after the network returns and Relay opens",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F6"],
    "tags": ["home-widgets", "regression"],
    "surfaces": ["relay-home-score-"],
    "run_on": {"device": ["rc2", "hw", "rc3-full"]},   # lanes behind the network conditioner (net_port)
}

SLUG = "pickleball"
SIDES = {"sides": [{"name": "Мы", "score": 0}, {"name": "Они", "score": 0}]}


def kill_relay(q):
    q.d.op("terminate")
    q.log("KILL Relay (the app switcher's swipe-up)")
    time.sleep(1.5)


def settle_and_hold(q, want, why):
    """The server has `want` and keeps it: another Relay launch and a wait do not send the ops again."""
    wait_server_scores(q, SLUG, want, timeout=40)
    q.launch()
    time.sleep(8)
    q.home()
    time.sleep(4)
    got = server_scores(q, SLUG)
    q.check(got == tuple(want), "%s: the server still has %s after a relaunch (got %s: %s)" %
            (why, tuple(want), got, "double" if sum(got) > sum(want) else "lost" if sum(got) < sum(want) else "ok"))
    to_page(q, 2)
    wait_scores(q, want, timeout=20, w=widget_at(q, 0))


def run(q):
    q.net("pass")
    start(q, [(SLUG, "Пиклбол", "scoreboard", SIDES, "🏓")])
    place(q, "Пиклбол", "m")
    w = widget_at(q, 0)
    els = controls(q, w)
    wait_scores(q, (0, 0), w=w)
    q.shot("start-0-0")
    try:
        rounds(q, w, els)
    finally:
        q.net("pass")


def rounds(q, w, els):
    q.flow_begin("HOME-F6", "offline «+» once, online, open Relay: exactly +1")
    q.net("offline")
    q.widget_tap(w, id="relay-home-score-plus-0", els=els)
    wait_scores(q, (1, 0), timeout=6, w=w)
    time.sleep(3)
    q.check(server_scores(q, SLUG) == (0, 0), "offline: the server has not seen the tap (%s)" % (server_scores(q, SLUG),))
    q.shot("r1-offline-1-0")
    q.net("pass")
    q.launch()
    q.home()
    settle_and_hold(q, (1, 0), "round 1")
    q.shot("r1-online-1-0")

    q.step("Round 2: offline, «+» under «Они» twice, Relay killed, «+» once more, online, open Relay: exactly +3")
    w = widget_at(q, 0)
    q.net("offline")
    q.widget_tap(w, id="relay-home-score-plus-1", settle=1.2, els=els)
    q.widget_tap(w, id="relay-home-score-plus-1", settle=1.2, els=els)
    wait_scores(q, (1, 2), timeout=6, w=w)
    kill_relay(q)
    q.widget_tap(w, id="relay-home-score-plus-1", settle=1.2, els=els)
    wait_scores(q, (1, 3), timeout=6, w=w)
    time.sleep(3)
    q.check(server_scores(q, SLUG) == (1, 0), "offline: the server still has 1 : 0 (%s)" % (server_scores(q, SLUG),))
    q.shot("r2-offline-1-3")
    q.net("pass")
    q.launch()
    q.home()
    settle_and_hold(q, (1, 3), "round 2")

    q.step("Round 3: offline «+», Relay opened while offline and killed, online, open Relay: exactly +1")
    w = widget_at(q, 0)
    q.net("offline")
    q.widget_tap(w, id="relay-home-score-plus-0", settle=1.2, els=els)
    wait_scores(q, (2, 3), timeout=6, w=w)
    q.launch()
    time.sleep(5)
    kill_relay(q)
    q.net("pass")
    q.launch()
    q.home()
    settle_and_hold(q, (2, 3), "round 3")
    q.shot("r3-online-2-3")
