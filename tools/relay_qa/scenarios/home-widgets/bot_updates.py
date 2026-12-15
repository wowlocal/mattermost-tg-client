"""HOME-F4 — the bot updates a placed card: Relay in the foreground, then in the background, then terminated → the
bot's relay_home_widget_update(current=…) → the widget shows the new step; the footer time is the update's. The pass
bars (review, «Flows changed»): foreground within 5 s of going Home; background (update, then Home) within 2 min;
terminated at the next timeline (≤ 30 min, `TERMINATED_WAIT` here) — every delay is logged.
Also HOME-F19 (two widgets of one card both update)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, add_widget, configure, find_widget, pick, place, start, to_page, widget_at, \
    widget_sees, widgets  # noqa: E402

META = {
    "id": "home-widgets/bot-updates",
    "title": "The bot updates the card: foreground, background, terminated (delays logged); two widgets of one card",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F4", "HOME-F19"],
    "tags": ["home-widgets"],
    "run_on": {"size": ["large", "small"]},
}

SMALL = []
TERMINATED_WAIT = float(os.environ.get("HW_TERMINATED_WAIT", "300"))


def stamps():
    return ["Обновлено в %s" % time.strftime("%H:%M"), "Обновлено в %s" % time.strftime("%H:%M",
                                                                                  time.localtime(time.time() - 60))]


def wait_widget(q, text, index, limit, what):
    t0 = time.time()
    to_page(q, 2)
    widget_sees(q, text, index=index, timeout=limit, exact=True, probe=False)
    took = time.time() - t0
    q.log("DELAY %s: %.0f s" % (what, took))
    return took


def run(q):
    fields = dict(PARCEL, current=0)
    start(q, [("parcel", "Посылка DHL", "progress", fields, "📦")])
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
    q.launch()
    q.seed("home_update", slug="parcel", fields={"current": 1})
    st = stamps()
    time.sleep(2.0)
    wait_widget(q, "33%", 0, 5, "foreground → Home")
    to_page(q, SMALL[0], exact=True)
    widget_sees(q, "Сортировка", index=SMALL[1], timeout=5)
    widget_sees(q, st, index=0)
    q.shot("after-foreground-update")

    q.step("Relay in the background (it went Home): the bot updates")
    q.seed("home_update", slug="parcel", fields={"current": 2})
    st = stamps()
    wait_widget(q, "67%", 0, 120, "background")
    widget_sees(q, st, index=0)
    q.shot("after-background-update")

    q.step("Relay terminated: the bot updates")
    q.d.op("terminate")
    q.log("TERMINATE Relay")
    q.seed("home_update", slug="parcel", fields={"current": 3})
    st = stamps()
    wait_widget(q, "100%", 0, TERMINATED_WAIT, "terminated")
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
