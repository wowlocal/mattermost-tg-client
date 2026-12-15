#!/usr/bin/env python3
"""Home Screen widget vectors (docs/relay-home-widgets.md D2; plugin 0.18.0): home-vectors.json.

An array of cases {name, template, fields, accepted, line?}:
- accepted: whether the server (infra/relay-browser/server/home.go, checkHomeFields) takes the fields; the Go tests
  (home_test.go) and the Hermes tests (tests/test_home_widgets.py) check it.
- line: the card's one-line text (accepted cases only), computed by the iOS client (RelayHomeWidgetKit), Hermes
  (relay_home_widget_list) and Android alike:
  - numbers are written in full: a whole number without a fraction (1240), else the shortest decimal (2.5, 0.00001);
    never an exponent. Strings as they are; a string that is empty after trimming counts as absent.
  - stat: value + unit (no space before %, ‰, °, °C, °F; one space before any other unit), else value + " " +
    caption, else value; "" when value is empty.
  - progress: «<label of steps[current]> · <percent>%»; percent = fields.percent clamped to 0…100, else
    current × 100 / (len(steps) − 1) (a single step is 100), rounded half up; either part may be alone; when neither
    exists, eta (or "").
  - list: the first row with a label: «label · value» (just the label when value is absent or empty), then « +N» for
    the other labelled rows (N > 0); "" without rows.
  - note: the first line of text that is not blank, trimmed; "" without text.
  - scoreboard: «<name0> <score0> : <score1> <name1>» with the names trimmed, the whole trimmed.
- Characters are Unicode code points (note text ≤ 600, side names ≤ 20); fields are at most 2048 bytes as compact
  JSON (UTF-8).

Run `python3 home_vectors.py` to write home-vectors.json next to it. The lines below are written by hand; Hermes'
implementation (relay_browser.home_widgets.home_line) is tested against them.
"""

import json
import os

CYR = "абвгдежзийклмнопрстуфхцчшщъыьэюя"


def cyr(n: int) -> str:
    return (CYR * (n // len(CYR) + 1))[:n]


def sized(n: int) -> dict:
    """stat fields whose compact JSON is exactly n bytes (the padding is in the title, so the line stays "1")."""
    base = {"title": "", "value": 1}
    pad = n - len(json.dumps(base, ensure_ascii=False, separators=(",", ":")).encode())
    return {"title": "a" * pad, "value": 1}


def ok(name, template, fields, line):
    return {"name": name, "template": template, "fields": fields, "accepted": True, "line": line}


def no(name, template, fields):
    return {"name": name, "template": template, "fields": fields, "accepted": False}


PARCEL_STEPS = ["Отправлена", "Сортировка", "В пути", "Доставлена"]

CASES = [
    # stat
    ok("stat percent is tight", "stat", {"title": "Build", "value": 42, "unit": "%"}, "42%"),
    ok("stat per mille is tight", "stat", {"value": 3, "unit": "‰"}, "3‰"),
    ok("stat degree is tight", "stat", {"value": 90, "unit": "°"}, "90°"),
    ok("stat celsius is tight", "stat", {"title": "Погода", "value": -3, "unit": "°C", "caption": "Москва",
                                          "spark": [-5, -4, -4, -3, -2, -3, -3], "tone": "info"}, "-3°C"),
    ok("stat fahrenheit is tight", "stat", {"value": 71.5, "unit": "°F"}, "71.5°F"),
    ok("stat other unit is spaced", "stat", {"title": "Котёл", "value": 1.4, "unit": "бар"}, "1.4 бар"),
    ok("stat unit wins over caption", "stat", {"value": "3", "unit": "green", "caption": "deploys"}, "3 green"),
    ok("stat value and caption", "stat", {"value": 1240, "caption": "шагов"}, "1240 шагов"),
    ok("stat empty unit falls to caption", "stat", {"value": 5, "unit": "", "caption": "задач"}, "5 задач"),
    ok("stat value alone", "stat", {"value": "OK"}, "OK"),
    ok("stat whole number in full", "stat", {"value": 12345678}, "12345678"),
    ok("stat whole float has no fraction", "stat", {"value": 1240.0}, "1240"),
    ok("stat small number never exponent", "stat", {"value": 0.00001}, "0.00001"),
    ok("stat empty value", "stat", {"value": "", "unit": "%"}, ""),
    ok("stat delta and trend are not in the line", "stat", {"value": 7, "delta": -2, "trend": "down"}, "7"),
    no("stat bool value is not a number", "stat", {"value": True}),
    no("stat no value", "stat", {"title": "x"}),
    no("stat null value", "stat", {"value": None}),
    no("stat unit not a string", "stat", {"value": 1, "unit": 5}),
    no("stat spark of 13", "stat", {"value": 1, "spark": list(range(13))}),
    no("stat spark with text", "stat", {"value": 1, "spark": [1, "2"]}),
    no("stat bad tone", "stat", {"value": 1, "tone": "great"}),
    no("stat bad trend", "stat", {"value": 1, "trend": "sideways"}),
    no("fields not an object", "stat", [1, 2]),
    # progress
    ok("progress parcel step", "progress", {"title": "Посылка DHL", "steps": PARCEL_STEPS, "current": 2,
                                            "eta": "завтра"}, "В пути · 67%"),
    ok("progress percent given", "progress", {"steps": PARCEL_STEPS, "current": 1, "percent": 40}, "Сортировка · 40%"),
    ok("progress last step", "progress", {"steps": PARCEL_STEPS, "current": 3}, "Доставлена · 100%"),
    ok("progress first step", "progress", {"steps": PARCEL_STEPS, "current": 0}, "Отправлена · 0%"),
    ok("progress one step is 100", "progress", {"steps": ["Готово"], "current": 0}, "Готово · 100%"),
    ok("progress percent alone rounds", "progress", {"percent": 72.4}, "72%"),
    ok("progress percent half rounds up", "progress", {"percent": 2.5}, "3%"),
    ok("progress percent bounds", "progress", {"percent": 100}, "100%"),
    ok("progress eta alone", "progress", {"eta": "≈ 2 дня"}, "≈ 2 дня"),
    ok("progress steps without current fall to eta", "progress", {"steps": PARCEL_STEPS, "eta": "в пятницу"}, "в пятницу"),
    ok("progress empty", "progress", {}, ""),
    no("progress current past the steps", "progress", {"steps": PARCEL_STEPS, "current": 4}),
    no("progress current fraction", "progress", {"steps": PARCEL_STEPS, "current": 1.5}),
    no("progress current bool", "progress", {"steps": PARCEL_STEPS, "current": True}),
    no("progress percent over 100", "progress", {"percent": 101}),
    no("progress percent below 0", "progress", {"percent": -1}),
    no("progress seven steps", "progress", {"steps": ["a", "b", "c", "d", "e", "f", "g"], "current": 0}),
    no("progress step not text", "progress", {"steps": ["a", 2], "current": 0}),
    # list
    ok("list checklist of 6", "list", {"title": "Купить", "rows": [{"label": "Молоко"}, {"label": "Хлеб"},
                                                                     {"label": "Сыр", "state": "ok"}, {"label": "Яйца"},
                                                                     {"label": "Кофе"}, {"label": "Яблоки"}]}, "Молоко +5"),
    ok("list value and more", "list", {"rows": [{"label": "Фото", "value": "54%"}, {"label": "Видео", "value": 31}]},
       "Фото · 54% +1"),
    ok("list one row with a number", "list", {"rows": [{"label": "A", "value": 2.5}]}, "A · 2.5"),
    ok("list empty value is the label", "list", {"rows": [{"label": "Хлеб", "value": ""}, {"label": "Сыр"}]}, "Хлеб +1"),
    ok("list no rows", "list", {"title": "Пусто", "rows": []}, ""),
    ok("list eight rows", "list", {"rows": [{"label": f"r{i}", "value": i} for i in range(8)]}, "r0 · 0 +7"),
    no("list nine rows", "list", {"rows": [{"label": f"r{i}"} for i in range(9)]}),
    no("list no rows key", "list", {"title": "x"}),
    no("list row without label", "list", {"rows": [{"value": 1}]}),
    no("list row with empty label", "list", {"rows": [{"label": ""}]}),
    no("list row value bool", "list", {"rows": [{"label": "a", "value": False}]}),
    no("list row bad state", "list", {"rows": [{"label": "a", "state": "great"}]}),
    # note
    ok("note first non-blank line", "note", {"title": "Встреча с Анной", "text": "\n  \n  Повестка: бюджет  \n• риски\n• сроки",
                                             "when": "2026-12-15T14:30:00+03:00"}, "Повестка: бюджет"),
    ok("note when alone (offset)", "note", {"title": "Созвон", "when": "2026-12-15T14:30:00+03:00"}, ""),
    ok("note when in UTC", "note", {"when": "2026-12-15T11:30:00Z"}, ""),
    ok("note when with fraction", "note", {"when": "2026-12-15T11:30:00.250+00:00"}, ""),
    ok("note when in ms", "note", {"text": "Позвонить", "when": 1765798200000}, "Позвонить"),
    ok("note caption and tone", "note", {"text": "Взять ноутбук", "caption": "Переговорка 3", "tone": "warn"}, "Взять ноутбук"),
    ok("note 600 characters", "note", {"text": cyr(600)}, cyr(600)),
    no("note 601 characters", "note", {"text": cyr(601)}),
    no("note nothing", "note", {"title": "x"}),
    no("note blank text", "note", {"text": "   \n "}),
    no("note text not a string", "note", {"text": 5}),
    no("note when without offset", "note", {"text": "x", "when": "2026-12-15T14:30:00"}),
    no("note when in words", "note", {"text": "x", "when": "tomorrow"}),
    no("note when zero", "note", {"text": "x", "when": 0}),
    no("note when fraction", "note", {"text": "x", "when": 1.5}),
    no("note when bool", "note", {"text": "x", "when": True}),
    no("note bad tone", "note", {"text": "x", "tone": "great"}),
    no("note caption not a string", "note", {"text": "x", "caption": 1}),
    # scoreboard
    ok("scoreboard start", "scoreboard", {"title": "Пиклбол", "sides": [{"name": "Мы", "score": 0}, {"name": "Они", "score": 0}]},
       "Мы 0 : 0 Они"),
    ok("scoreboard full", "scoreboard", {"title": "Пиклбол", "sides": [{"name": "Мы", "score": 7}, {"name": "Они", "score": 5}],
                                         "caption": "Сет 2", "serving": 1, "step": 1, "tone": "ok"}, "Мы 7 : 5 Они"),
    ok("scoreboard max score and step", "scoreboard", {"sides": [{"name": "A", "score": 9999}, {"name": "B", "score": 10}],
                                                       "step": 100}, "A 9999 : 10 B"),
    ok("scoreboard empty name", "scoreboard", {"sides": [{"name": "", "score": 3}, {"name": "Они", "score": 5}]}, "3 : 5 Они"),
    ok("scoreboard names trimmed", "scoreboard", {"sides": [{"name": " Мы ", "score": 1}, {"name": "Они ", "score": 2}]},
       "Мы 1 : 2 Они"),
    ok("scoreboard 20-character names", "scoreboard", {"sides": [{"name": cyr(20), "score": 1}, {"name": "B", "score": 2}]},
       cyr(20) + " 1 : 2 B"),
    ok("scoreboard whole float score", "scoreboard", {"sides": [{"name": "A", "score": 3.0}, {"name": "B", "score": 0}]}, "A 3 : 0 B"),
    no("scoreboard 21-character name", "scoreboard", {"sides": [{"name": cyr(21), "score": 1}, {"name": "B", "score": 2}]}),
    no("scoreboard score below 0", "scoreboard", {"sides": [{"name": "A", "score": -1}, {"name": "B", "score": 0}]}),
    no("scoreboard score over 9999", "scoreboard", {"sides": [{"name": "A", "score": 10000}, {"name": "B", "score": 0}]}),
    no("scoreboard score fraction", "scoreboard", {"sides": [{"name": "A", "score": 2.5}, {"name": "B", "score": 0}]}),
    no("scoreboard score as text", "scoreboard", {"sides": [{"name": "A", "score": "3"}, {"name": "B", "score": 0}]}),
    no("scoreboard score bool", "scoreboard", {"sides": [{"name": "A", "score": True}, {"name": "B", "score": 0}]}),
    no("scoreboard one side", "scoreboard", {"sides": [{"name": "A", "score": 0}]}),
    no("scoreboard three sides", "scoreboard", {"sides": [{"name": "A", "score": 0}, {"name": "B", "score": 0}, {"name": "C", "score": 0}]}),
    no("scoreboard no sides", "scoreboard", {"title": "x"}),
    no("scoreboard missing name", "scoreboard", {"sides": [{"score": 0}, {"name": "B", "score": 0}]}),
    no("scoreboard missing score", "scoreboard", {"sides": [{"name": "A"}, {"name": "B", "score": 0}]}),
    no("scoreboard serving 2", "scoreboard", {"sides": [{"name": "A", "score": 0}, {"name": "B", "score": 0}], "serving": 2}),
    no("scoreboard step 0", "scoreboard", {"sides": [{"name": "A", "score": 0}, {"name": "B", "score": 0}], "step": 0}),
    no("scoreboard step 101", "scoreboard", {"sides": [{"name": "A", "score": 0}, {"name": "B", "score": 0}], "step": 101}),
    # size and templates
    ok("fields of 2048 bytes", "stat", sized(2048), "1"),
    no("fields of 2049 bytes", "stat", sized(2049)),
    no("chart is not a home template yet", "chart", {"kind": "line", "points": [1, 2, 3]}),
    no("snapshot is not a home template yet", "snapshot", {"app": "a", "widget": "w"}),
    no("unknown template", "gauge", {"value": 1}),
]


def main():
    for c in CASES:
        if c["name"] == "fields of 2048 bytes" or c["name"] == "fields of 2049 bytes":
            n = len(json.dumps(c["fields"], ensure_ascii=False, separators=(",", ":")).encode())
            assert n == int(c["name"].split()[2]), n
    names = [c["name"] for c in CASES]
    assert len(names) == len(set(names)), "duplicate names"
    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "home-vectors.json")
    with open(out, "w", encoding="utf-8") as f:
        json.dump(CASES, f, ensure_ascii=False, indent=1)
        f.write("\n")
    print(out, len(CASES), "cases")


if __name__ == "__main__":
    main()
