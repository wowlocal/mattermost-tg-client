"""The flow of bot-updates (short timelines) and bot-updates-real (iOS's own 30 min)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, widget_text, add_widget, configure, debug_home, find_widget, pick, place, start, to_page, widget_at, \
    widget_sees, widgets  # noqa: E402

SMALL = []
TIMELINE = 60           # seconds between the extension's timelines in the short form
SHORT_WAIT = 420        # iOS may serve a due timeline some minutes late
# the review's pass bar: «within 2 min while the app is alive, else at the next timeline (≤ 30 min)»; iOS suspends a
# backgrounded Relay within seconds and widget push is P3, so both waits allow a whole timeline and log the delay
REAL_WAIT = 1900
REAL_TIMELINE = 30 * 60  # the visibility target, distinct from the test's timeout for collecting evidence
FOREGROUND_LIMIT = 5.0


def stamps():
    return ["Обновлено в %s" % time.strftime("%H:%M"), "Обновлено в %s" % time.strftime("%H:%M",
                                                                                  time.localtime(time.time() - 60))]


def next_poll(elapsed, limit):
    """Keep long waits cheap, with closer reads around the expected reload and the visibility deadline."""
    interval = 3 if elapsed < 30 else 20
    for boundary in ((120, REAL_TIMELINE) if limit == REAL_WAIT else (TIMELINE,)):
        if boundary - 35 <= elapsed <= boundary:
            interval = 1
    return max(0, min(interval, limit - elapsed))


def wait_widget(q, text, index, limit, what):
    t0 = time.monotonic()
    observed = None
    to_page(q, 2)
    while time.monotonic() - t0 < limit:
        if any(t.label.strip() == text for t in widget_text(q, w=widget_at(q, index))):
            observed = time.monotonic() - t0
            break
        time.sleep(next_poll(time.monotonic() - t0, limit))
    widget_sees(q, text, index=index, timeout=5, exact=True, probe=False)
    if observed is None:
        observed = time.monotonic() - t0
    q.log("DELAY %s: %.2f s to the first positive read" % (what, observed))
    if limit == REAL_WAIT:
        part = what + " within 30 min"
        if observed <= REAL_TIMELINE:
            q.covered(part)
        else:
            q.not_covered(part, "the first positive read at %.2f s cannot prove the 30 min deadline" % observed)
    return observed


def set_timeline(q, seconds):
    """The extension's next timeline after `seconds` (0: the released 30 min). Relay must be in the foreground."""
    got = (debug_home(q, "timeline", s=str(seconds)).get("extra") or {}).get("homeTimeline")
    q.check(got == seconds, "this build has the short widget timelines (home op=timeline): %r" % got)


def foreground_update(q):
    """HOME-F4: time the update itself. Waiting for page dots before the first read used to take over 5 s."""
    medium = widget_at(q, 0)  # its frame on the page we are about to leave, already verified at 0%
    q.launch()
    q.see(id="relay-tabbar-accessory", timeout=10)
    started = time.monotonic()
    q.seed("home_update", slug="parcel", fields={"current": 1})
    st = stamps()
    time.sleep(2.0)           # the original foreground interval
    q.at_once()
    q.home()
    q.at_once()               # a positive, timed observation of the known widget on the returning page
    time.sleep(0.6)
    remaining = max(0, FOREGROUND_LIMIT - (time.monotonic() - started))
    widget_sees(q, "33%", w=medium, timeout=remaining, exact=True, probe=False)
    took = time.monotonic() - started
    q.log("DELAY foreground request to visible 33%%: %.2f s" % took)
    q.check(took <= FOREGROUND_LIMIT, "the foreground update is visible within 5 s (%.2f s)" % took)
    # Confirm the same value against the widget's current position, independently of the timed crop.
    widget_sees(q, "33%", index=0, timeout=5, exact=True, probe=False)
    return st


def updates(q, timeline, limit):
    fields = dict(PARCEL, current=0)
    start(q, [("parcel", "Посылка DHL", "progress", fields, "📦")])
    q.launch()
    set_timeline(q, timeline)
    q.flow_begin("HOME-F19", "two widgets of one card")
    place(q, "Посылка DHL", "m")
    to_page(q, 2)
    add_widget(q, "s")
    pg, idx = find_widget(q, "Удерживайте")
    q.check(pg is not None, "the new small widget is on page %s" % pg)
    to_page(q, pg, exact=True)
    configure(q, idx, "Посылка DHL")
    pick(q, "Посылка DHL")
    SMALL[:] = [pg, idx]
    to_page(q, pg, exact=True)
    widget_sees(q, "Отправлена", index=idx)
    to_page(q, 2)
    widget_sees(q, "0%", index=0, exact=True, probe=False)

    q.flow_begin("HOME-F4", "the bot updates while Relay is in the foreground")
    st = foreground_update(q)
    to_page(q, SMALL[0], exact=True)
    widget_sees(q, "Сортировка", index=SMALL[1], timeout=5)
    widget_sees(q, st, index=0)
    q.shot("after-foreground-update")

    q.step("Relay in the background (it went Home): the bot updates")
    q.seed("home_update", slug="parcel", fields={"current": 2})
    st = stamps()
    wait_widget(q, "67%", 0, limit, "background")
    widget_sees(q, st, index=0)
    q.shot("after-background-update")

    q.step("Relay terminated: the bot updates")
    q.d.op("terminate")
    q.log("TERMINATE Relay")
    q.seed("home_update", slug="parcel", fields={"current": 3})
    st = stamps()
    wait_widget(q, "100%", 0, limit, "terminated")
    widget_sees(q, st, index=0)
    q.shot("after-terminated-update")

    q.flow_begin("HOME-F19", "removing one widget leaves the other")
    from _hw_common import jiggle, remove_widget, unjiggle  # noqa: E402
    to_page(q, SMALL[0], exact=True)
    jiggle(q)
    remove_widget(q, widgets(q)[SMALL[1]])
    unjiggle(q)
    to_page(q, 2)
    widget_sees(q, "100%", index=0)
    q.check(find_widget(q, "Посылка DHL")[0] is not None, "the medium widget is still there")
