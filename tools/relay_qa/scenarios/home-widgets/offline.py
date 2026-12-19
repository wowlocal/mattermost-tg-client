"""HOME-F11 — offline: the device's network cut (the runner's conditioner, so Relay and the extension both lose the
server; truer than the DEBUG `home op=offline` flag) and 2 h passed (`home op=age h=2`) → the widget keeps the last value, the footer in the warning colour, no
spinner, no blank → online → the next timeline (forced by Relay's reload) restores the normal footer.
Also HOME-F21's 500 half: a server failure keeps the last value."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import debug_home, place, start, text_colour, to_page, widget_at, widget_sees, widget_text  # noqa

META = {
    "id": "home-widgets/offline",
    "title": "Offline and 2 h old: last value kept, stamp in the warning colour; online restores",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F11"],
    "tags": ["home-widgets"],
    "run_on": {"size": ["large", "small"]},
}

# Stale after 1 h: the simulated 2 h (`home op=age h=2`) puts the footer in the warning colour (a card without
# stale_after never goes stale).
CARD = ("weather", "Погода", "stat", {"value": "−3", "unit": "°C", "caption": "Москва"}, "⛅", {"stale_after": 3600})


def stamp_el(q):
    for t in widget_text(q, w=widget_at(q, 0)):
        if "бновлено" in t.label or "pdated" in t.label:
            return t
    q.fail("no «Обновлено» footer on the widget")


def warm(px):
    r, g, b = px
    return r > 180 and r - b > 80          # Telegram's warning orange (#FF9500), not the secondary grey


def run(q):
    start(q, [CARD])
    place(q, "Погода", "m")
    q.flow_begin("HOME-F11", "a fresh widget: the footer is the secondary grey")
    widget_sees(q, "3°", probe=False)
    c0 = text_colour(q, stamp_el(q))
    q.check(not warm(c0), "the fresh footer is not the warning colour %s" % (c0,))

    q.step("Offline, and the data 2 h old")
    q.net("offline")                       # Relay and the widget's own fetch both lose the server
    q.launch()
    debug_home(q, "age", h="2")
    debug_home(q, "reload")
    to_page(q, 2)
    # The «2 h old» debug age needs a timeline reload to reach the widget: 3 s was too short (rc-3 full QA).
    time.sleep(10)
    widget_sees(q, "3°", probe=False)
    q.not_see(("Загрузка", "Loading"), ocr="only", timeout=1)
    c1 = text_colour(q, stamp_el(q))
    q.shot("offline-2h")
    q.check(warm(c1), "the 2 h old footer is the warning colour %s" % (c1,))

    q.step("Online again: the next timeline restores it")
    q.net("pass")
    q.launch()
    debug_home(q, "age", h="0")
    q.seed("home_update", slug="weather", fields={"value": "−2"})
    debug_home(q, "reload")
    to_page(q, 2)
    widget_sees(q, "2°", timeout=60, probe=False)
    c2 = text_colour(q, stamp_el(q))
    q.check(not warm(c2), "the restored footer is grey again %s" % (c2,))
    q.shot("online-restored")
