"""HOME-F9 — deleted / re-posted: the bot removes the card → the placed widget says «Виджет удалён» (after Relay's
foreground) → a tap opens Relay; Edit Widget lists no deleted card. The bot posts the same slug again → per review
decision 10 (key = account|bot.slug, which wins over the flow's draft text) the placed widget shows the card again,
and the picker lists it."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, close_edit, configure, frontmost_is_relay, open_widget, place, post_card, start, \
    to_page, wait_catalog, widget_sees  # noqa: E402

META = {
    "id": "home-widgets/deleted-reposted",
    "title": "Removed card: «Виджет удалён», tap opens Relay, gone from the picker; re-posted slug comes back",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F9"],
    "tags": ["home-widgets"],
}

WEATHER = ("weather", "Погода", "stat", {"value": "−3", "unit": "°C"}, "⛅")


def run(q):
    start(q, [("parcel", "Посылка DHL", "progress", PARCEL, "📦"), WEATHER])
    place(q, "Посылка DHL", "m")
    q.flow_begin("HOME-F9", "the bot removes the card")
    out = q.seed("home_remove", slug="parcel")
    q.check(out.get("removed") is True, "the bot removed «parcel»")
    q.launch()
    time.sleep(3)
    to_page(q, 2)
    widget_sees(q, ("Виджет удалён", "Widget deleted"), timeout=20, probe=False)
    q.shot("deleted")
    q.step("Edit Widget lists no deleted card")
    to_page(q, 2)
    rows = configure(q, 0, None, current=("Виджет удалён", "Widget deleted", "Посылка DHL"))
    joined = " | ".join(r.label for r in rows)
    q.check("Погода" in joined, "the picker lists the live card")
    q.check(joined.count("Посылка DHL") == 0, "the picker does not list the deleted card: %r" % joined[:300])
    q.shot("picker-after-delete")
    close_edit(q)

    q.step("The bot posts the same slug again")
    post_card(q, "parcel", "Посылка DHL", "progress", dict(PARCEL, current=1), "📦")
    q.launch()
    q.check(wait_catalog(q, "parcel"), "Relay has the re-posted card")
    to_page(q, 2)
    widget_sees(q, "Сортировка", timeout=30, probe=False)
    q.shot("reposted")

    q.step("The flow's «tap opens Relay» on a deleted widget (last, so the rest is tested; seen ignored once, see widget-tap-deleted)")
    q.seed("home_remove", slug="parcel")
    q.launch()
    time.sleep(3)
    to_page(q, 2)
    widget_sees(q, ("Виджет удалён", "Widget deleted"), timeout=20, probe=False)
    open_widget(q)
    time.sleep(2)
    q.check(frontmost_is_relay(q), "Relay is in front after the tap on the deleted widget")
