"""PERF-004: the strip's waves play when something happens, then settle into a still frame and stop drawing.

The strip reused Telegram's call-bar waves, which redrew 60 times a second for the whole agent task (~43 % of a core on
the simulator). Now they move for a moment when the strip appears and when its state changes (working → needs you →
done), then rest: the recorded frames of the waves' band stop changing, and the debug state's `strip.wavesMoving`
(whether the display link runs) turns false. Before the fix the band never stops and the key is absent.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, open_bot_dm, seed, strip  # noqa: E402

META = {
    "id": "strip/waves-settle",
    "title": "The strip's waves move when it appears or changes, then rest as a still frame",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F1", "STRIP-F2"],
    "tags": ["browser", "strip", "regression", "perf"],
    "bugs": ["PERF-004"],
    "surfaces": ["relay-agent-status-bar"],
}

# A burst is 2.5 s at full speed and 0.9 s of slowing down; then nothing moves.
SETTLED_AFTER = 4.5
STILL = 0.5     # mean pixel difference (0–255) of the band against the last frame: a still band
MOVING = 2.0    # ... and a band whose waves move


def strip_state(q):
    return (q.setup("agent-browser", do="state").get("extra") or {}).get("strip") or {}


def band(q, bar):
    """Where the waves move: the bar's lower part and the crests hanging below it (not the system status bar's clock)."""
    return (bar.x, bar.y + bar.h - 20, bar.w, 30)


def check_settles(q, name, state, flow):
    """Seeds `state`, records the strip from then on, and checks the waves moved at first and were still at the end."""
    q.flow_begin(flow[0], flow[1])
    started = []

    def action():
        started.append(time.time())
        seed(q, state)
        time.sleep(SETTLED_AFTER + 2.0)

    frames = q.record(name, action, fps=10)
    bar = strip(q)
    motion = q.frame_motion(frames, band(q, bar))
    # After the bar's slide (0.3 s) and before the burst slows down (2.5 s).
    early = [m for t, m in motion if 1.0 <= t <= 2.4]
    late = [m for t, m in motion if t >= SETTLED_AFTER + 0.5]
    q.log("MOTION %s early %s late %s" % (name, [round(m, 1) for m in early], [round(m, 1) for m in late]))
    q.check(bool(early) and max(early) >= MOVING, "%s: the waves move right after the change (max %.1f)" % (name, max(early or [0])))
    if late:
        q.check(max(late) <= STILL, "%s: the waves are still %.1f s after it (max %.1f)" % (name, SETTLED_AFTER, max(late)))
    else:
        # simctl recordVideo writes a frame only when the screen changes: a recording that ends before the action did
        # (it slept SETTLED_AFTER + 2 s) means nothing on screen moved after its last frame, the waves included (rc-4
        # smoke: 44 frames for "needs" in a still DM). Waves that kept moving would have kept the frames coming.
        end = motion[-1][0] if motion else 0.0
        q.check(bool(motion) and end < SETTLED_AFTER + 0.5,
                "%s: the screen stopped changing %.1f s after the change (no frame after it; the waves are still)" % (name, end))
    s = strip_state(q)
    q.check(s.get("wavesMoving") is False, "%s: the strip's waves stopped drawing (strip.wavesMoving = %r)" % (name, s.get("wavesMoving")))
    q.shot("strip-settled-" + state)


def run(q):
    chat_list(q)
    seed(q, "off")
    time.sleep(1.0)
    check_settles(q, "waves-appear", "working", ("STRIP-F1", "the strip appears: waves, then a still frame"))
    # The person opens a chat (a real tap): the strip stays, still; then the agent needs them there.
    open_bot_dm(q)
    time.sleep(1.0)
    s = strip_state(q)
    q.check(s.get("wavesMoving") is False, "a screen change alone does not replay the waves (strip.wavesMoving = %r)" % s.get("wavesMoving"))
    check_settles(q, "waves-needs", "needs", ("STRIP-F2", "the agent needs the person: waves again, then still"))
    seed(q, "off")
