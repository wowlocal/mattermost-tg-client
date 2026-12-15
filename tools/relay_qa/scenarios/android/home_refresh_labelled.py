"""Android: the widget's ↻ (refresh) is a button TalkBack can name («Обновить»), like iOS's `relay-home-refresh`
(«Обновить»). Found 2026-12-15 on rc-2 (e27175e95): the RemoteViews ImageButton has no content description, so
TalkBack says only «Button» and a person who cannot see the glyph cannot tell what it does."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _home_android import PARCEL, home, open_chat, pin_from_chat, reset, widgets  # noqa: E402

META = {
    "id": "android/home-refresh-labelled",
    "title": "Android: the widget's ↻ has a TalkBack label",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-A1"],
    "tags": ["home-widgets", "android", "regression"],
    "bugs": ["HOME-007"],
    "platforms": ["android"],
}


def run(q):
    reset(q)
    q.seed("home_post", slug="parcel", title="Посылка DHL", template="progress", fields=PARCEL, visual="📦")
    home(q)
    if not widgets(q):
        open_chat(q)
        pin_from_chat(q)
        home(q)
    q.see("Посылка DHL", id="relay_home_title", timeout=15)
    r = q.see(id="relay_home_refresh")
    q.shot("widget")
    q.check(bool(r.label.strip()), "↻ has a label for TalkBack: %r" % r.label)
