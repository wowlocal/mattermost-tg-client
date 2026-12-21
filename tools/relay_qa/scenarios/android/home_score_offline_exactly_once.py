"""Android: scoreboard taps made offline count exactly once (selftest 2026-12-21, the owner's phone check moved to the
emulator): with the network off, «+» on the Home Screen widget; network back; open Relay → the count went up by
exactly the taps made (no loss, no double), on the widget and on the server, and stays so after another relaunch.

Rounds on one «Пиклбол» widget: (1) offline «+» once → online → open Relay: +1; (2) offline «+» twice, Relay swiped
away from Recents, «+» once more → online → open Relay: +3; (3) offline «+», Relay opened while offline and swiped
away → online → open Relay: +1.

«Offline» is the lane's network conditioner: the account is signed in through 127.0.0.1:<net_port> (adb reverse), so
Relay and its widget lose the server as with the phone's network off. The lane signs in here when it is signed out."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _home_android import goto_widget, home, open_chat, pin_from_chat, reset  # noqa: E402

META = {
    "id": "android/home-score-offline-exactly-once",
    "title": "Android: offline scoreboard taps reach the server exactly once after the network returns and Relay opens",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-A6"],
    "tags": ["home-widgets", "android", "regression"],
    "platforms": ["android"],
    "run_on": {"device": ["selftest-android"]},   # a lane behind the network conditioner (net_port)
}

SLUG, TITLE = "pickleball", "Пиклбол"


def server_scores(q):
    for w in q.seed("home_person_list").get("widgets", []):
        if w.get("slug") == SLUG:
            return tuple(int(s.get("score", 0)) for s in w["fields"]["sides"])
    return None


def widget_scores(q):
    a, b = q.find(id="relay_home_score0"), q.find(id="relay_home_score1")
    return (int(a[0].label), int(b[0].label)) if a and b and a[0].label.isdigit() and b[0].label.isdigit() else None


def wait_widget(q, want, timeout=8.0):
    deadline = time.time() + timeout
    while True:
        got = widget_scores(q)
        if got == tuple(want):
            q.assertions += 1
            q.log("WIDGET-SCORES %s" % (got,))
            return
        if time.time() > deadline:
            q.fail("the widget shows %s, not %s" % (got, tuple(want)))
        time.sleep(0.8)


def wait_server(q, want, timeout=40.0):
    t0 = time.time()
    while True:
        got = server_scores(q)
        if got == tuple(want):
            q.assertions += 1
            q.log("SERVER-SCORES %s after %.1f s" % (got, time.time() - t0))
            return
        if time.time() - t0 > timeout:
            q.fail("the server has %s, not %s, after %.0f s" % (got, tuple(want), timeout))
        time.sleep(0.5)


def swipe_away(q):
    """Recents, then the Relay card swiped up (a person closing the app)."""
    q.d.op("button", name="187")
    q.real_inputs += 1
    time.sleep(2.0)
    q.swipe("up", at=(0.5, 0.5), distance=0.4)
    q.log("SWIPED Relay away in Recents")
    time.sleep(1.5)
    home(q, find_widgets=False)


def signed_in(q):
    port = (q.seeder.cfg if q.seeder else {}).get("net_port")
    q.d.op("prepare", ports=[8065, 8895, 8893] + ([port] if port else []))
    q.launch()
    time.sleep(3)
    if not q.find(id="relay_server_field"):
        return
    q.step("Sign in through the lane's conditioner")
    server, user, password = q.person_login()
    q.tap(id="relay_server_field")
    q.d.op("button", name=" ".join(["123"] + ["67"] * 40))   # end of the field, then delete its address
    q.type(server)
    q.tap(id="relay_connect_button", timeout=10)
    time.sleep(3.0)
    q.tap(id="relay_login_field", timeout=10)
    q.type(user)
    q.tap(id="relay_password_field")
    q.type(password, secret=True)
    q.tap(id="relay_login_button")
    time.sleep(10.0)
    q.not_see(id="relay_server_field", timeout=3)


def tap_plus(q, side, settle=1.5):
    q.tap(id="relay_home_plus%d" % side, settle=settle)


def settle_and_hold(q, want, why):
    wait_server(q, want)
    q.launch()
    time.sleep(8)
    goto_widget(q, TITLE)
    time.sleep(4)
    got = server_scores(q)
    q.check(got == tuple(want), "%s: the server still has %s after a relaunch (got %s)" % (why, tuple(want), got))
    wait_widget(q, want, timeout=20)


def run(q):
    q.net("pass")
    signed_in(q)
    reset(q)
    q.seed("home_post", slug=SLUG, title=TITLE, template="scoreboard",
           fields={"sides": [{"name": "Мы", "score": 0}, {"name": "Они", "score": 0}]})
    if not goto_widget(q, TITLE):
        open_chat(q)
        pin_from_chat(q)
        goto_widget(q, TITLE)
    q.see(TITLE, id="relay_home_title", timeout=15)
    wait_widget(q, (0, 0), timeout=20)
    q.shot("start-0-0")
    try:
        rounds(q)
    finally:
        q.net("pass")


def rounds(q):
    q.flow_begin("HOME-A6", "offline «+» once, online, open Relay: exactly +1")
    q.net("offline")
    tap_plus(q, 0)
    wait_widget(q, (1, 0))
    time.sleep(3)
    q.check(server_scores(q) == (0, 0), "offline: the server has not seen the tap (%s)" % (server_scores(q),))
    q.shot("r1-offline-1-0")
    q.net("pass")
    q.launch()
    time.sleep(4)
    home(q, find_widgets=False)
    settle_and_hold(q, (1, 0), "round 1")
    q.shot("r1-online-1-0")

    q.step("Round 2: offline «+» under «Они» twice, Relay swiped away, «+» once more, online, open Relay: exactly +3")
    q.net("offline")
    tap_plus(q, 1)
    tap_plus(q, 1)
    wait_widget(q, (1, 2))
    q.launch()
    time.sleep(3)
    swipe_away(q)
    goto_widget(q, TITLE)
    tap_plus(q, 1)
    wait_widget(q, (1, 3))
    time.sleep(3)
    q.check(server_scores(q) == (1, 0), "offline: the server still has 1 : 0 (%s)" % (server_scores(q),))
    q.shot("r2-offline-1-3")
    q.net("pass")
    q.launch()
    time.sleep(4)
    home(q, find_widgets=False)
    settle_and_hold(q, (1, 3), "round 2")

    q.step("Round 3: offline «+», Relay opened while offline and swiped away, online, open Relay: exactly +1")
    q.net("offline")
    tap_plus(q, 0)
    wait_widget(q, (2, 3))
    q.launch()
    time.sleep(5)
    swipe_away(q)
    q.net("pass")
    q.launch()
    time.sleep(4)
    home(q, find_widgets=False)
    settle_and_hold(q, (2, 3), "round 3")
    q.shot("r3-online-2-3")
