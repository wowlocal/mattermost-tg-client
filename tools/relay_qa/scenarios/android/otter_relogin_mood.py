"""Android (QA, black box): the otter's mood belongs to the account on screen. An agent task is working (the bot's real
command, SEED; allowed by a real tap), then the person logs out and logs in again: the fresh session has no task, so
the otter must be idle, not the previous session's «thinking». Seen 2026-12-17 after dave → qa-otter-android: the
new account's otter stayed violet «thinking»."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import chat_list, ensure_on, expect, mood_of, otter, wait_mood  # noqa: E402

META = {
    "id": "android/otter-relogin-mood",
    "title": "Android: after logging out and in, the otter does not keep the old session's mood",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F10"],
    "tags": ["android", "otter", "regression"],
    "bugs": ["OTTE-008"],
    "platforms": ["android"],
    "run_on": {"device": ["otter-android", "rc2-android"]},
}


def logout(q):
    q.tap(("Settings", "Настройки"), exact=True, below=q.screen_h * 0.85)
    time.sleep(1.5)
    # Settings' ⋮ is «Дополнительные параметры» in Telegram-Android's Russian (older builds: «Другие параметры»), and
    # its log-out item reads «Выход» (QA rc-3 final, bd54eca27; the lead's label check 20261220-123356).
    q.tap(("More options", "Дополнительные параметры", "Другие параметры"), exact=True)
    time.sleep(1.2)
    q.tap(("Log out", "Выход", "Выйти"), exact=True)
    time.sleep(1.5)
    rows = [e for e in q.find(("Log Out", "Выход", "Выйти")) if e.y > 200]
    expect(q, bool(rows), "no «Log Out» row")
    q.tap_xy(rows[0].cx, rows[0].cy, "«Log Out»")
    time.sleep(1.5)
    btn = [e for e in q.find(("Log out", "Выйти", "Выход"), type="Button")]
    expect(q, bool(btn), "no confirmation")
    q.tap_xy(btn[-1].cx, btn[-1].cy, "confirm «Log out»")
    time.sleep(4.0)


def login(q):
    server, user, password = q.person_login()
    q.tap(id="relay_connect_button", timeout=10)
    time.sleep(3.0)
    q.tap(id="relay_login_field", timeout=10)
    q.type(user)
    q.tap(id="relay_password_field")
    q.type(password, secret=True)
    q.tap(id="relay_login_button")
    time.sleep(10.0)


def run(q):
    chat_list(q)
    ensure_on(q)
    q.flow_begin("OTTER-F10", "a working task, then log out and in")
    cmd = q.seed("agent_command", action="open", url="http://127.0.0.1:8895/dns.html", title="otter relogin",
                 timeout_ms=60000)
    try:
        deadline = time.time() + 20
        while time.time() < deadline:
            if q.find(("Allow", "Разрешить"), exact=True, type="Button"):
                q.tap(("Allow", "Разрешить"), exact=True, type="Button")
                break
            if mood_of(q) == "thinking":
                break
            time.sleep(0.5)
        expect(q, wait_mood(q, "thinking", timeout=20) == "thinking", "the otter is not thinking during the task")
        q.seed("agent_result", id=cmd["id"], wait=30)
    finally:
        q.seed("agent_cancel", id=cmd["id"])
    logout(q)
    login(q)
    o = otter(q, timeout=15)
    expect(q, o is not None, "no otter after logging in again")
    q.shot("after-relogin")
    m = wait_mood(q, "idle", timeout=15)
    expect(q, m == "idle", "after logging out and in the otter still shows %r (the old session's task)" % mood_of(q))
