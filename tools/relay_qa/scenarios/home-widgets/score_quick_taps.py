"""Three quick «+» taps on the scoreboard widget (0.15 s apart, as a person scores a rally twice): once the widget shows
the server's score it keeps showing it — an older score never comes back (HOME-F6).

Found 2026-12-16 on rc-2 142bee642f (HOME-014): after three «+» under «Мы» the widget read 3 : 0, and 3 s later it
showed 2 : 0 although the server had 3 : 0 (hw and rc2 lanes); later taps showed the right score. The widget is read
every ~2 s for 20 s after each burst, so a moment's flash of an older score is
caught; on a flash the screen is kept as evidence.

The widget is read as drawn (OCR of the score strip), not by its accessibility tree: on the bad build the tree said
3 : 3 while the Home Screen kept showing a frame from inside the score's roll animation («3 : 2», the «2» half-rolled)
for minutes — the render SpringBoard keeps once the live view goes."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import controls, drawn_scores, place, score_band, start, wait_server_scores, widget_at  # noqa: E402

META = {
    "id": "home-widgets/score-quick-taps",
    "title": "Quick «+» taps on the scoreboard widget: a shown newer score never goes back to an older one",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F6"],
    "tags": ["home-widgets", "regression"],
    "bugs": ["HOME-014"],
    "surfaces": ["relay-home-score-"],
    "run_on": {"device": ["hw", "rc2", "rc-fresh", "rc3-full"]},
}

# From 2 : 2: Vision does not read a lone «0» (nor reliably a «1»), so the board never draws one here.
SIDES = {"sides": [{"name": "Мы", "score": 2}, {"name": "Они", "score": 2}], "caption": "Сет 1"}
WATCH_S = 24.0


def watch(q, band, want, label):
    """Reads the widget for WATCH_S s: it must reach `want` and, once it showed it, never show anything else."""
    t0 = time.time()
    seen, reached = [], None
    while time.time() - t0 < WATCH_S:
        got = drawn_scores(q, band)
        at = time.time() - t0
        if got is None:
            continue
        if not seen or seen[-1][1] != got:
            seen.append((round(at, 1), got))
        if got == want and reached is None:
            reached = at
        elif reached is not None and got != want:
            q.shot("%s-flash" % label, settle=0)
            q.log("WIDGET-SCORES-SEQUENCE %s" % seen)
            q.fail("the widget showed %s : %s %.1f s after the burst although it had shown %s : %s at %.1f s "
                   "(the server has %s : %s)" % (got[0], got[1], at, want[0], want[1], reached, want[0], want[1]))
    q.log("WIDGET-SCORES-SEQUENCE %s" % seen)
    if reached is None:
        q.shot("%s-never" % label, settle=0)
    q.check(reached is not None, "the widget draws the server's %s : %s within %.0f s of the burst and keeps it (drawn: %s)"
            % (want[0], want[1], WATCH_S, seen))


def wait_drawn(q, band, want, timeout=20.0):
    deadline = time.time() + timeout
    while True:
        got = drawn_scores(q, band)
        if got == tuple(want):
            q.assertions += 1
            q.log("WIDGET-DRAWS %s" % (got,))
            return
        if time.time() > deadline:
            q.fail("the widget draws %s, not %s" % (got, tuple(want)))
        time.sleep(0.8)


def run(q):
    start(q, [("pickleball", "Пиклбол", "scoreboard", SIDES, "🏓")])
    q.flow_begin("HOME-F6", "quick taps on the scoreboard widget")
    place(q, "Пиклбол", "m")
    w = widget_at(q, 0)
    els = controls(q, w)
    band = score_band(q, w)
    wait_drawn(q, band, (2, 2))

    q.step("«+» under «Мы» three times, 0.15 s apart")
    q.widget_taps(w, "relay-home-score-plus-0", count=3, gap=0.15, els=els, settle=0.1)
    wait_server_scores(q, "pickleball", (5, 2), timeout=8)
    watch(q, band, (5, 2), "mine")
    q.shot("quick-5-2")

    q.step("«+» under «Они» three times, 0.15 s apart")
    q.widget_taps(w, "relay-home-score-plus-1", count=3, gap=0.15, els=els, settle=0.1)
    wait_server_scores(q, "pickleball", (5, 5), timeout=8)
    watch(q, band, (5, 5), "theirs")
    q.shot("quick-5-5")
