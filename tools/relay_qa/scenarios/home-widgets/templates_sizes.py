"""HOME-F3 — every template × size (v1: stat, progress, list (8 rows), note (`when` 25 min ahead), scoreboard; small,
medium, large; review: no chart, extra large or snapshot in v1) → nothing clipped mid-glyph, no «…» on a title under
18 characters, the values readable, «через 25 мин» counts down → light and dark each screenshotted (tinted and clear
are SpringBoard's Customize sheet: hand-checked, see the QA report). The lock screen's accessory families are
`home-widgets/lock-screen`."""
import datetime
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, add_widget, configure, pick, remove_all, start, to_page, widget_at, widget_sees, \
    widget_text  # noqa: E402

META = {
    "id": "home-widgets/templates-sizes",
    "title": "Five templates × three sizes, light and dark: titles whole, values readable, «через N мин» counts down",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F3"],
    "tags": ["home-widgets"],
    "run_on": {"size": ["large", "small"]},
}


def when_in(minutes):
    t = datetime.datetime.now().astimezone() + datetime.timedelta(minutes=minutes)
    return t.replace(microsecond=0).isoformat()


ROWS = [{"label": "Пункт %d" % i, "value": "%d шт" % i, "state": ("ok", "warn", "bad", "info")[i % 4]}
        for i in range(1, 9)]
CARDS = [
    ("boiler", "Котёл", "stat", {"value": "1.4", "unit": "бар", "caption": "Давление", "delta": "+0.1",
                                  "trend": "up", "spark": [1.1, 1.2, 1.2, 1.3, 1.25, 1.3, 1.35, 1.4], "tone": "ok"},
     "🔥"),
    ("parcel", "Посылка DHL", "progress", PARCEL, "📦"),
    ("shopping", "Покупки", "list", {"rows": ROWS}, "🛒"),
    ("meeting", "Встреча", "note", {"text": "• Бюджет Q1\n• Найм дизайнера\n• Релиз 2.0", "when": None}, "🗓"),
    ("pickleball", "Пиклбол", "scoreboard", {"sides": [{"name": "Мы", "score": 7}, {"name": "Они", "score": 5}],
                                             "caption": "Сет 2", "serving": 0}, "🏓"),
]
# what each size must show (any of the strings)
EXPECT = {
    "boiler": {"s": ["1.4", "1,4"], "m": ["1.4", "1,4"], "l": ["Давление"]},
    "parcel": {"s": ["В пути"], "m": ["В пути"], "l": ["Сортировка"]},
    "shopping": {"s": ["Пункт 2"], "m": ["Пункт 3"], "l": ["Пункт 8"]},
    "meeting": {"s": ["Бюджет"], "m": ["через 2"], "l": ["Релиз 2.0"]},
    "pickleball": {"s": ["Они"], "m": ["Они"], "l": ["Сет 2"]},
}


def run(q):
    cards = [tuple(c) for c in CARDS]
    meeting = dict(CARDS[3][3], when=when_in(25))
    cards[3] = (CARDS[3][0], CARDS[3][1], CARDS[3][2], meeting, CARDS[3][4])
    start(q, cards)
    q.flow_begin("HOME-F3", "templates × sizes")
    current = None
    for size in ("s", "m", "l"):
        remove_all(q, pages=(2,))
        to_page(q, 2)
        add_widget(q, size)
        current = None
        for slug, title, template, fields, visual in cards:
            configure(q, 0, title, current=current)
            pick(q, title)
            current = title
            to_page(q, 2)
            widget_sees(q, title, probe=False)
            widget_sees(q, EXPECT[slug][size], timeout=8)
            texts = [t.label for t in widget_text(q, w=widget_at(q, 0))]
            q.check(not any(t.startswith(title[:4]) and ("…" in t or "..." in t) for t in texts),
                    "%s/%s: the title is whole: %r" % (template, size, texts))
            q.shot("%s-%s-light" % (template, size))
            q.d.op("appearance", mode="dark")
            time.sleep(2.0)
            q.shot("%s-%s-dark" % (template, size))
            q.d.op("appearance", mode="light")
            time.sleep(1.0)
            if slug == "meeting" and size == "m":
                q.step("«через N мин» counts down (per-minute timeline entries)")
                first = [t for t in widget_sees(q, "через", probe=False) if "через" in t]
                time.sleep(75)
                later = widget_sees(q, "через", probe=False)
                q.check(first and [t for t in later if "через" in t] != first,
                        "the countdown moved: %r → %r" % (first, [t for t in later if "через" in t]))
