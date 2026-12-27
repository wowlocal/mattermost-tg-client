"""OTTER-F10's «!» badge (docs/relay-otter.md: needsYou → an orange «!» top-right of the window): a person taps the badge
itself, where the eye goes. rc-3 gate coverage: `relay-otter-badge` was seen by every otter scenario but never tapped.
The badge is part of the window (no touches of its own), so a tap on it is a tap on the otter: the agent's chat sheet
opens, as from anywhere on the window. The task that needs the person is the debug remote's demo task (SETUP).

Flow: the agent needs the person → the «!» shows → tap the «!» → the agent's sheet → close it → still true: the otter
still says it needs the person (opening the sheet answers nothing), and it is back at its corner."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import OTTER, close_sheet, expect, otter, reset, tab, to_root, wait_mood  # noqa: E402

META = {"id": "otter/badge-tap", "title": "A tap on the otter's «!» badge opens the agent's sheet",
        "spec": "docs/relay-otter.md", "flows": [], "tags": ["otter"], "surfaces": [OTTER]}

BADGE = "relay-otter-badge"


def demo(q, state):
    q.setup("agent-browser", do="island-demo", state=state)
    time.sleep(0.6)


def run(q):
    reset(q)
    demo(q, "off")
    to_root(q, "chats")
    tab(q, "Chats", "Чаты")
    demo(q, "needs")
    expect(q, wait_mood(q, "needsYou"), "the otter does not say it needs the person")
    o = otter(q)
    expect(q, "badge" in (o.value or ""), "no «!» badge while the agent needs the person (%r)" % o.value)
    b = q.see(id=BADGE, timeout=4)
    q.log("otter %.0f,%.0f %.0fx%.0f, badge %.0f,%.0f %.0fx%.0f" % (o.x, o.y, o.w, o.h, b.x, b.y, b.w, b.h))
    expect(q, b.x >= o.x + o.w / 2 and b.y <= o.y + o.h / 2, "the badge is not top-right on the window")
    q.shot("badge")
    q.step("Tap the «!» badge")
    q.tap(id=BADGE)
    time.sleep(1.5)
    q.see(id="relay-agent-sheet", timeout=8)
    q.shot("sheet-from-badge")
    close_sheet(q)
    q.not_see(id="relay-agent-sheet", timeout=4)
    back = otter(q)
    expect(q, abs(back.x - o.x) < 3 and abs(back.y - o.y) < 3,
           "the otter is not back at its corner (%.0f,%.0f, was %.0f,%.0f)" % (back.x, back.y, o.x, o.y))
    expect(q, wait_mood(q, "needsYou", timeout=4), "the otter stopped saying it needs the person after the sheet")
    demo(q, "off")
    reset(q)
