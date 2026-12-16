"""A tap on a widget whose card the bot removed opens Relay (HOME-F9: «the placed widget shows «Виджет удалён» → tap
opens Relay»).

Seen twice on 2026-12-16 (rc-2 8c72977c07, iPhone in home-widgets/deleted-reposted and the iPad by hand): the deleted
widget ignored the tap and SpringBoard stayed in front; this scenario then passed on the iPad, so it is intermittent
and not filed yet."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, frontmost_is_relay, open_widget, place, start, to_page, widget_sees  # noqa: E402

META = {
    "id": "home-widgets/widget-tap-deleted",
    "title": "A tap on a «Виджет удалён» widget opens Relay",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F9"],
    "tags": ["home-widgets"],
}


def run(q):
    start(q, [("parcel", "Посылка DHL", "progress", PARCEL, "📦")])
    place(q, "Посылка DHL", "m")
    q.flow_begin("HOME-F9", "the bot removes the card; the person taps the widget")
    q.seed("home_remove", slug="parcel")
    q.launch()
    time.sleep(3)
    to_page(q, 2)
    widget_sees(q, ("Виджет удалён", "Widget deleted"), timeout=20)
    q.shot("deleted")
    open_widget(q)
    time.sleep(2)
    q.check(frontmost_is_relay(q), "Relay is in front after the tap")
