"""Android, OTTER-F10 + OTTER-F11 with the real dev bot (Hermes, QA black box): the person asks the agent in its DM for
a browser task; the otter must think while it works, then `done`/`idle` once the turn ends. Nothing is seeded: the
turn is the real bot's (it answers only carol, bob and dave: lane otter-android-dave). The mood is read from the
window's content description about once a second through the whole turn and the sequence asserted.

This is the real-bot form of android/otter-moods-task (rc-3 known issue: the agent page stays «browsing» after its
command, so the otter never leaves thinking)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import BOT, chat_list, composer, expect, mood_of, otter  # noqa: E402

META = {
    "id": "android/otter-moods-hermes",
    "title": "Android: the real agent's turn drives the otter: thinking, then done/idle",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F10", "OTTER-F11"],
    "tags": ["android", "otter", "regression"],
    "bugs": ["OTTE-007"],
    "platforms": ["android"],
    "run_on": {"device": ["otter-android-dave"]},
}

ASK = "Open http://127.0.0.1:8895/dns.html in the browser and tell me in one sentence how many products it lists. Do not tap anything."
ALLOW = ("Allow", "Разрешить")


def run(q):
    chat_list(q)
    otter(q, timeout=8)
    q.flow_begin("OTTER-F11", "the person asks the real agent; its turn drives the otter")
    q.tap(BOT)
    time.sleep(2.0)
    c = composer(q)
    expect(q, c is not None, "no composer in the agent's DM")
    q.tap_xy(c.cx, c.cy, "the DM's composer")
    q.type(ASK)
    q.tap(("Send", "Отправить"), exact=True)
    # rc-4: no otter inside the agent's chat (the chat shows the turn); back to the chat list, where it shows it.
    time.sleep(0.5)
    q.key("back")
    seq = []
    allowed = False
    start = time.time()
    idle_since = None
    while time.time() - start < 300:
        m = mood_of(q) or "-"
        if not seq or seq[-1] != m:
            seq.append(m)
            q.log("MOOD %s (+%.0f s)" % (m, time.time() - start))
            if m != "-":
                q.shot("mood-%s" % m)
        if not allowed and q.find(ALLOW, exact=True):
            q.shot("consent")
            q.tap(ALLOW, exact=True)
            allowed = True
        if m == "idle" and any(x in seq for x in ("thinking", "speaking", "done")):
            idle_since = idle_since or time.time()
            if time.time() - idle_since > 12:
                break
        else:
            idle_since = None
        time.sleep(0.5)
    q.log("mood sequence: %s" % " → ".join(seq))
    q.shot("end")
    expect(q, "thinking" in seq, "the otter never thought during the agent's turn (%s)" % seq)
    expect(q, seq[-1] == "idle", "the otter did not settle back to idle after the agent's turn ended (%s)" % seq)
    q.key("back")
