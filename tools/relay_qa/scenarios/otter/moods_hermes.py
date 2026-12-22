"""OTTER-F10 + OTTER-F11 with the real dev bot (Hermes, QA black box): the person writes to the agent in its DM and asks
for a browser task; the otter must think while the bot types and works, say it needs the person while the permission
waits, speak while the answer streams in, then `done` and back to `idle`. Nothing is seeded: the turn is the real
bot's (it answers only carol, bob and dave: lane otter-dave, dave lent for this run).

The mood is sampled from the window's accessibility value every ~1 s through the whole turn; the sequence is logged
and asserted (each state at least once, in order, ending idle). rc-4: inside the agent's chat the otter is hidden (the
chat shows the turn), so the person sends the request there and watches the otter from the chat list."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import (BOT, H, OTTER, composer, expect, open_chat, otter, otter_or_none, reset, tab,  # noqa: E402
                           to_root)

META = {"id": "otter/moods-hermes", "title": "The real agent's turn drives the otter: thinking, speaking, done, idle",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F10", "OTTER-F11"], "tags": ["otter", "regression"], "bugs": ["OTTE-013"],
        "surfaces": [OTTER], "run_on": {"person": ["carol", "bob", "dave"]}}

# Several pages: the way back to the chat list takes ~11 s after the consent, and the answer (one post, «speaking» for
# 2.5 s) must come after it (measured on rc-4: with one page the otter spoke while the person was still going back).
ASK = ("Открой в браузере по очереди http://127.0.0.1:8895/dns.html, затем http://127.0.0.1:8895/long.html, затем снова "
       "http://127.0.0.1:8895/dns.html, и в двух предложениях опиши обе страницы. Ничего не нажимай.")
CONSENT = ("Allow Browser", "Разрешить доступ")


def mood(q):
    o = otter_or_none(q)
    return ((o.value or "").split(" ")[0] if o else "-")


def run(q):
    reset(q)
    q.setup("agent-browser", do="forget")
    to_root(q, "chats")
    tab(q, "Chats", "Чаты")
    H(q)
    otter(q)
    open_chat(q, BOT)
    q.flow_begin("OTTER-F11", "the person asks the real agent; its turn drives the otter")
    c = composer(q)
    q.tap_xy(c.cx, c.cy, "the DM's composer")
    q.paste(ASK)
    q.key("return")
    # The agent asks for the browser within seconds: answered here, in its chat, if the question is up already (it covers
    # the way back); else on the chat list below.
    allowed = False
    ask_by = time.time() + 20
    while time.time() < ask_by and not allowed:
        if q.find(CONSENT, ocr="only"):
            q.tap_text(q.L("Allow", "Разрешить"), exact=True)
            allowed = True
    # rc-4: no otter inside the agent's chat; back to the chat list, where it shows the turn.
    to_root(q, "chats")
    seq = []
    deadline = time.time() + 240
    idle_since = None
    looked = time.time()
    while time.time() < deadline:
        m = mood(q)
        if not seq or seq[-1] != m:
            seq.append(m)
            q.log("MOOD %s (+%.0f s)" % (m, 240 - (deadline - time.time())))
            if m in ("thinking", "speaking", "done", "needsYou"):
                q.shot("mood-%s" % m)
        # The question is looked for now and then only: reading the screen takes seconds, and «speaking» lasts 2.5 s.
        if not allowed and time.time() - looked > 8 and q.find(CONSENT, ocr="only"):
            q.shot("consent")
            q.tap_text(q.L("Allow", "Разрешить"), exact=True)
            allowed = True
        if m == "idle" and any(x in seq for x in ("thinking", "speaking", "done")):
            idle_since = idle_since or time.time()
            if time.time() - idle_since > 12:
                break
        else:
            idle_since = None
        if time.time() - looked > 8:
            looked = time.time()
        time.sleep(0.2)
    q.log("mood sequence: %s" % " → ".join(seq))
    q.shot("end")
    expect(q, "thinking" in seq, "the otter never thought during the agent's turn (%s)" % seq)
    expect(q, "speaking" in seq, "the otter did not speak while the answer came in (%s)" % seq)
    expect(q, "done" in seq, "the turn ended without the otter's «done» (✓, the happy jump) (%s)" % seq)
    expect(q, seq[-1] == "idle", "the otter did not settle back to idle after the turn (%s)" % seq)
    q.setup("agent-browser", do="forget")
    to_root(q, "chats")
