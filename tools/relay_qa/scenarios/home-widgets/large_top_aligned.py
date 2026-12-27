"""A large widget's body starts right under its title, as on the medium size (D2's table; Apple's and Telegram's
widgets): a note, a progress and a list card in turn on one large widget, each read by OCR — the first body line sits
just under the title row and the spare room is at the bottom, above the «Обновлено» band.

Found 2026-12-16 on rc-2 142bee642f (HOME-013): the large card centred its body vertically, so a short body floated in
the middle (note-l: its text started ~130 pt under the title; progress and list ~80 pt)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, configure, pick, place, start, to_page, widget_at, widget_sees, \
    widget_text  # noqa: E402

META = {
    "id": "home-widgets/large-top-aligned",
    "title": "Large widgets: the body starts right under the title, the spare room is at the bottom",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F3"],
    "tags": ["home-widgets", "regression"],
    "bugs": ["HOME-013"],
    "run_on": {"device": ["hw", "rc2", "rc-fresh", "rc3-full"]},
}

ROWS = [{"label": "Пункт %d" % i, "value": "%d шт" % i} for i in range(1, 4)]
CARDS = [
    ("meeting", "Встреча", "note", {"text": "• Бюджет Q1\n• Найм дизайнера\n• Релиз 2.0"}, "🗓"),
    ("parcel", "Посылка DHL", "progress", PARCEL, "📦"),
    ("shopping", "Покупки", "list", {"rows": ROWS}, "🛒"),
]
# (title, the first body line's text)
CHECKS = [("Встреча", "Бюджет"), ("Посылка DHL", "В пути"), ("Покупки", "Пункт 1")]
# The title row is 20 pt, the gap under it 8 pt: the first body line's top is within this of the title's bottom
# (OCR boxes are tight around the glyphs). The bad build left 80–130 pt.
MAX_GAP = 24


def measure(q, w, title, first, state):
    widget_sees(q, first, w=w, timeout=15)
    texts = widget_text(q, w=w)
    # the title, or it without its first letter (Vision reads «Покупки» as «Локупки»)
    head = [t for t in texts if title.lower() in t.label.lower() or title[1:].lower() in t.label.lower()]
    body = [t for t in texts if first.lower() in t.label.lower() and t not in head]
    stamp = [t for t in texts if "бновлено" in t.label or "pdated" in t.label]
    if not head or not body:
        q.fail("OCR of the %s card lacks the title %r or %r: %r" % (state, title, first, [t.label for t in texts]))
    h, b = head[0], sorted(body, key=lambda t: t.y)[0]
    gap = b.y - (h.y + h.h)
    lowest = max(t.y + t.h for t in texts if t not in stamp)
    room = (stamp[0].y - lowest) if stamp else -1
    q.log("LAYOUT %s: title %.0f..%.0f, first line %r at %.0f (gap %.0f pt), spare room above the stamp %.0f pt" % (
        state, h.y, h.y + h.h, b.label, b.y, gap, room))
    q.shot("large-%s" % state)
    q.check(gap <= MAX_GAP, "large %s: the first body line starts %.0f pt under the title (≤ %d)" % (state, gap, MAX_GAP))
    if stamp:
        q.check(room > gap, "large %s: the spare room (%.0f pt) is at the bottom, not under the title (%.0f pt)" % (
            state, room, gap))


def run(q):
    start(q, CARDS)
    q.flow_begin("HOME-F3", "a large widget with a note, then a progress, then a list card")
    idx = place(q, "Встреча", "l")
    to_page(q, 2)
    w = widget_at(q, idx)
    measure(q, w, CHECKS[0][0], CHECKS[0][1], "note")
    current = CHECKS[0][0]
    for (title, first), state in zip(CHECKS[1:], ("progress", "list")):
        q.step("Edit Widget → «%s»" % title)
        configure(q, idx, title, current=current)
        pick(q, title)
        to_page(q, 2)
        w = widget_at(q, idx)
        measure(q, w, title, first, state)
        current = title
