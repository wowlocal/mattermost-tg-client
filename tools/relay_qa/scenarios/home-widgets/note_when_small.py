"""A note's «when» reads «через N мин» and fits the small widget (spec D2 table: «`when` as «через 25 мин»»; review
17: per-minute entries, not a seconds timer).

Found 2026-12-15 on rc-2 8c72977c07 (HOME-009): the small note widget shows «00:07 · 15 мин 5…» — a seconds countdown cut off
with «…», and no «через»."""
import datetime
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import place, start, widget_at, widget_sees, widget_text  # noqa: E402

META = {
    "id": "home-widgets/note-when-small",
    "title": "Note «when» on the small widget: «через N мин», whole",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F3"],
    "tags": ["home-widgets", "regression"],
    "bugs": ["HOME-009"],
}


def run(q):
    when = (datetime.datetime.now().astimezone() + datetime.timedelta(minutes=25)).replace(microsecond=0).isoformat()
    start(q, [("meeting", "Встреча", "note", {"text": "• Бюджет Q1\n• Найм дизайнера", "when": when}, "🗓")])
    q.flow_begin("HOME-F3", "a small note widget 25 minutes before the meeting")
    place(q, "Встреча", "s")
    widget_sees(q, "Встреча")
    texts = [t.label for t in widget_text(q, w=widget_at(q, 0))]
    q.shot("note-small")
    line = [t for t in texts if "мин" in t or ":" in t and "Обновлено" not in t]
    q.check(any("через" in t for t in texts), "the when line says «через …»: %r" % texts)
    q.check(not any("…" in t or "..." in t for t in line), "the when line is whole: %r" % line)
