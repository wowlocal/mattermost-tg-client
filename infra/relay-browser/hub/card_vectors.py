#!/usr/bin/env python3
"""The Hub card's shared rules, the reference implementation, and the generator of their vectors in compact-lines.json.

iOS (RelayAppsCore: RelayHubCardFit, RelayHubCardVisual, RelayHubInlineMetrics) and Android (relay-agent:
HubCardFit, HubCardVisual, HubCardGrid) implement the same rules and test every case of compact-lines.json:

- **Fit (option B, owner 2026-12-07):** a card's headline (its value line, else its title, drawn in the value's style)
  is measured with a shared width table, not the platform's font, so both platforms decide alike. The table holds,
  per character, the wider of SF Pro Bold (iOS UIKit, 15 pt, tracking included) and Roboto Medium (Android's bold, rmedium.ttf, 15 dp), in
  1/1000 em; characters outside it: zero-width marks 0, emoji 1400, anything else 1000. The headline fits a half
  card when units * 15 <= half_text * 1000, half_text = floor((grid - 8) / 2) - 24 - (40 with a visual). A card
  that does not fit takes the whole row, still one line (an ellipsis only if it does not fit there either).
- **Rows:** half cards pair in order; a full card takes its own row, placed after the pair that is open when it comes
  (so a half card waiting for a partner pairs with the next half card instead of standing alone); a half card with no
  half card after it takes the row alone (never a lone tile at the left). Nothing else is reordered.
- **Visual (optional, the bot's `visual`):** {icon: <emoji>} or {chart: spark | bars | ring} drawn from the
  template's fields; nothing else draws (no slot; the text starts at the padding). No bot avatar on the card.

    python3 card_vectors.py                 # rewrite the generated sections of compact-lines.json
    python3 card_vectors.py --table M.json  # also replace the width table (M.json: {chars, table} from the measuring)
    python3 card_vectors.py --check         # exit 1 when compact-lines.json differs from what this would write
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
VECTORS = HERE / "compact-lines.json"

FONT_SIZE = 15
GAP = 8
CARD = 56
PADDING = 12
VISUAL = 30
VISUAL_GAP = 10
ZERO = [(0x0300, 0x036F), (0x200B, 0x200F), (0x2060, 0x2064), (0xFE00, 0xFE0F), (0x1F3FB, 0x1F3FF), (0xE0000, 0xE007F)]
EMOJI = [(0x1F000, 0x1FAFF), (0x2600, 0x27BF), (0x2B00, 0x2BFF)]
EMOJI_UNITS = 1400
DEFAULT_UNITS = 1000


def load():
    return json.loads(VECTORS.read_text(encoding="utf-8"))


class Widths:
    def __init__(self, widths: dict):
        self.map = {ord(c): w for c, w in zip(widths["chars"], widths["em"])}

    def units(self, text: str) -> int:
        total = 0
        for ch in text:
            cp = ord(ch)
            w = self.map.get(cp)
            if w is None:
                if any(a <= cp <= b for a, b in ZERO):
                    w = 0
                elif any(a <= cp <= b for a, b in EMOJI):
                    w = EMOJI_UNITS
                else:
                    w = DEFAULT_UNITS
            total += w
        return total


def half_text(grid: float, visual: bool) -> int:
    return math.floor((grid - GAP) / 2) - 2 * PADDING - ((VISUAL + VISUAL_GAP) if visual else 0)


def fits_half(widths: Widths, text: str, grid: float, visual: bool) -> bool:
    return widths.units(text) * FONT_SIZE <= half_text(grid, visual) * 1000


def rows(spans: list[str]) -> list[list[int]]:
    """The cards' rows (indexes): half cards pair in order; a full card takes its own row, after the pair that is
    open when it comes (a half card waiting for its partner takes the next half card, not the row alone); a half card
    with no half card after it takes the row alone. Nothing else moves."""
    out, pending, deferred = [], None, []
    for i, span in enumerate(spans):
        if span == "full":
            if pending is None:
                out.append([i])
            else:
                deferred.append(i)
        elif pending is None:
            pending = i
        else:
            out.append([pending, i])
            out.extend([f] for f in deferred)
            pending, deferred = None, []
    if pending is not None:
        out.append([pending])
    out.extend([f] for f in deferred)
    return out


def frames(spans: list[str], grid: float) -> tuple[list[list[int]], int]:
    """{x, y, w, h} per card (in the cards' order) from the grid's origin, and the grid's height (0 without cards)."""
    g = math.floor(grid)
    half = math.floor((grid - GAP) / 2)
    out = [None] * len(spans)
    y = 0
    for row in rows(spans):
        if len(row) == 2:
            out[row[0]] = [0, y, half, CARD]
            out[row[1]] = [half + GAP, y, g - half - GAP, CARD]
        else:
            out[row[0]] = [0, y, g, CARD]
        y += CARD + GAP
    return out, (y - GAP if out else 0)


# MARK: the visual

# ASCII digits only, after spaces, tabs or newlines; a comma is a decimal point ("2,5"; "1,240" is 1.24).
NUMBER = re.compile(r"^[ \t\n]*(-?[0-9]+(?:[.,][0-9]+)?)")


def _num(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        return float(v) if math.isfinite(v) else None
    if isinstance(v, str):
        m = NUMBER.match(v)
        if m:
            return float(m.group(1).replace(",", "."))
    return None


def _r(x: float) -> float:
    return round(x, 3)


def visual(widget: dict) -> dict | None:
    """The card's visual: {kind: icon, text} | {kind: spark|bars, values: 0…1} | {kind: ring, value: 0…1} | None."""
    v = widget.get("visual")
    if not isinstance(v, dict):
        return None
    icon = v.get("icon")
    if isinstance(icon, str):
        text = icon.strip()
        return {"kind": "icon", "text": text} if 0 < len(text) <= 8 else None
    chart = v.get("chart")
    template = widget.get("template")
    f = widget.get("fields") if template else None
    if not isinstance(f, dict):
        f = widget.get("data") if template and isinstance(widget.get("data"), dict) else None
    if not isinstance(f, dict):
        return None
    spark = [float(x) for x in (f.get("spark") or []) if isinstance(x, (int, float)) and not isinstance(x, bool)
             and math.isfinite(x)][:12] if isinstance(f.get("spark"), list) else []
    if chart == "spark":
        if template != "stat" or len(spark) < 2:
            return None
        lo, hi = min(spark), max(spark)
        # Halved first: a range near ±1e308 overflows to infinity otherwise.
        return {"kind": "spark", "values": [_r(0.5 if hi == lo else (x / 2 - lo / 2) / (hi / 2 - lo / 2)) for x in spark]}
    if chart == "bars":
        values = []
        if template == "stat":
            values = spark
        elif template == "list" and isinstance(f.get("rows"), list):
            rows = [r for r in f["rows"] if isinstance(r, dict) and isinstance(r.get("label"), str) and r["label"].strip()][:4]
            values = [n for n in (_num(r.get("value")) for r in rows) if n is not None]
        if len(values) < 2:
            return None
        top = max(max(values), 0.0)
        if top <= 0:
            return None
        return {"kind": "bars", "values": [_r(max(0.0, x) / top) for x in values]}
    if chart == "ring":
        percent = None
        if template == "progress":
            p = f.get("percent")
            if isinstance(p, (int, float)) and not isinstance(p, bool) and math.isfinite(p):
                percent = min(100.0, max(0.0, float(p)))
            else:
                steps = [s for s in (f.get("steps") or []) if (isinstance(s, str) and s.strip()) or _num(s) is not None and not isinstance(s, str)][:6] if isinstance(f.get("steps"), list) else []
                c = f.get("current")
                if len(steps) > 1 and isinstance(c, (int, float)) and not isinstance(c, bool) and math.isfinite(c):
                    cur = int(min(len(steps) - 1, max(0, math.floor(c))))
                    percent = cur * 100.0 / (len(steps) - 1)
        elif template == "stat":
            value, unit = f.get("value"), f.get("unit")
            if isinstance(unit, str) and unit.strip() == "%":
                percent = _num(value)
            elif unit in (None, "") and isinstance(value, str) and value.strip().endswith("%"):
                percent = _num(value)
            if percent is not None:
                percent = min(100.0, max(0.0, percent))
        return None if percent is None else {"kind": "ring", "value": _r(percent / 100.0)}
    return None


# MARK: generated sections

FIT = [
    # (text, grid, visual, note)
    ("21.12 · нет слотов", 378, False, "the owner's МИД card on a 402 pt iPhone, no visual: half"),
    ("21.12 · нет слотов", 378, True, "the same with a visual: the row"),
    ("Данные приняты", 378, False, "the owner's DHL card, no visual"),
    ("Данные приняты", 378, True, "with a visual"),
    ("78%", 378, True, "short"),
    ("128 мс", 378, True, "short Cyrillic unit"),
    ("Staging · 412 +2", 378, False, "a list's line"),
    ("Staging · 412 +2", 378, True, "a list's line with a visual"),
    ("API · В норме +3", 378, False, "the demo list"),
    ("Тесты · 33%", 378, True, "the demo progress"),
    ("Shipped · 50%", 378, True, "progress, Latin"),
    ("Посылка прибыла в пункт выдачи", 378, False, "long Russian: the row"),
    ("Deploy blocked: waiting for review", 378, False, "long Latin: the row"),
    ("Waiting for review", 378, False, "Latin near the edge"),
    ("Ожидает проверки", 378, False, "Cyrillic near the edge"),
    ("Ожидает проверки", 416, False, "a 440 pt Pro Max"),
    ("Ожидает проверки", 387.4, False, "a 411 dp Android phone (1080 px at 2.625)"),
    ("Сборка 412 · тесты", 387.4, True, "Android, a visual"),
    ("1 240 € осталось", 378, False, "money"),
    ("✈️ SU 1234 · 18:40", 378, False, "an emoji in the text (1400) and its variation selector (0)"),
    ("Очередь · Задержка +2", 378, False, "a list's long line"),
    ("Kühlschrank leer", 378, False, "Latin-1 letters"),
]

GRID = [
    ("all half, even", ["half", "half", "half", "half"], 378),
    ("odd last spans", ["half", "half", "half"], 378),
    ("a full card takes its own row", ["half", "half", "full", "half", "half"], 378),
    ("a half before a full pairs with the next half; the full card follows the pair", ["half", "full", "half", "half"], 378),
    ("two fulls wait for the pair", ["half", "full", "full", "half", "half"], 378),
    ("a half with no half after it takes the row alone, before the fulls", ["half", "half", "half", "full"], 378),
    ("the owner's mix", ["half", "half", "half", "full", "half", "half"], 416),
    ("full first", ["full", "half", "half", "half"], 378),
    ("all full", ["full", "full"], 378),
    ("one card", ["half"], 378),
    ("none", [], 378),
    ("odd grid width: the right card takes the extra point", ["half", "half"], 379),
    ("a fractional Android grid (411 dp phone)", ["half", "half", "full"], 387.4),
]

NEW_CASES = [
    {"name": "stat long Russian caption (the owner's МИД card)", "widget": {"title": "МИД · 20:20", "slug": "mid", "template": "stat",
     "fields": {"title": "МИД · 20:20", "value": "21.12", "caption": "· нет слотов", "tone": "warn"}, "visual": {"icon": "🛂"}},
     "expect": {"title": "МИД · 20:20", "line": "21.12 · нет слотов"}},
    {"name": "list long Russian value (the owner's DHL card)", "widget": {"title": "Посылка DHL 8083", "slug": "dhl", "template": "list",
     "fields": {"title": "Посылка DHL 8083", "rows": [{"label": "Данные приняты"}]}},
     "expect": {"title": "Посылка DHL 8083", "line": "Данные приняты"}},
    {"name": "visual icon", "widget": {"title": "Weather", "slug": "w", "template": "stat", "fields": {"title": "Berlin", "value": 21, "unit": "°"},
     "visual": {"icon": " ☀️ "}}, "expect": {"title": "Berlin", "line": "21°"}},
    {"name": "visual icon too long draws nothing", "widget": {"title": "W", "slug": "w", "template": "stat", "fields": {"title": "W", "value": 1},
     "visual": {"icon": "not an emoji"}}, "expect": {"title": "W", "line": "1"}},
    {"name": "visual spark from stat", "widget": {"title": "Latency", "slug": "lat", "template": "stat",
     "fields": {"title": "Тренд", "value": 128, "unit": "мс", "spark": [140, 135, 131, 128]}, "visual": {"chart": "spark"}},
     "expect": {"title": "Тренд", "line": "128 мс"}},
    {"name": "visual spark flat", "widget": {"title": "T", "slug": "t", "template": "stat", "fields": {"title": "T", "value": 5, "spark": [5, 5, 5]},
     "visual": {"chart": "spark"}}, "expect": {"title": "T", "line": "5"}},
    {"name": "visual spark needs two numbers", "widget": {"title": "T", "slug": "t", "template": "stat", "fields": {"title": "T", "value": 5, "spark": [5]},
     "visual": {"chart": "spark"}}, "expect": {"title": "T", "line": "5"}},
    {"name": "visual spark not on progress", "widget": {"title": "P", "slug": "p", "template": "progress", "fields": {"title": "P", "percent": 40},
     "visual": {"chart": "spark"}}, "expect": {"title": "P", "line": "40%"}},
    {"name": "visual bars from stat spark", "widget": {"title": "Steps", "slug": "s", "template": "stat",
     "fields": {"title": "Шаги", "value": "8 200", "spark": [4000, 8200, 0, -5]}, "visual": {"chart": "bars"}},
     "expect": {"title": "Шаги", "line": "8 200"}},
    {"name": "visual bars from list values", "widget": {"title": "Storage", "slug": "st", "template": "list",
     "fields": {"title": "Состав хранилища", "rows": [{"label": "Фото", "value": "54%"}, {"label": "Видео", "value": "31%"}, {"label": "Другое", "value": 15}]},
     "visual": {"chart": "bars"}}, "expect": {"title": "Состав хранилища", "line": "Фото · 54% +2"}},
    {"name": "visual bars list without numbers draws nothing", "widget": {"title": "S", "slug": "s", "template": "list",
     "fields": {"title": "Сервисы", "rows": [{"label": "API", "value": "В норме"}, {"label": "Очередь", "value": "Задержка"}]},
     "visual": {"chart": "bars"}}, "expect": {"title": "Сервисы", "line": "API · В норме +1"}},
    {"name": "visual ring from progress percent", "widget": {"title": "Load", "slug": "l", "template": "progress", "fields": {"title": "Загрузка", "percent": 64},
     "visual": {"chart": "ring"}}, "expect": {"title": "Загрузка", "line": "64%"}},
    {"name": "visual ring from progress step", "widget": {"title": "Build", "slug": "b", "template": "progress",
     "fields": {"title": "Сборка", "steps": ["Сборка", "Тесты", "Выкладка"], "current": 1}, "visual": {"chart": "ring"}},
     "expect": {"title": "Сборка", "line": "Тесты · 50%"}},
    {"name": "visual ring from stat percent", "widget": {"title": "Battery", "slug": "b", "template": "stat", "fields": {"title": "Battery", "value": 130, "unit": "%"},
     "visual": {"chart": "ring"}}, "expect": {"title": "Battery", "line": "130%"}},
    {"name": "visual ring from stat value text", "widget": {"title": "Disk", "slug": "d", "template": "stat", "fields": {"title": "Disk", "value": "42.5%"},
     "visual": {"chart": "ring"}}, "expect": {"title": "Disk", "line": "42.5%"}},
    {"name": "visual ring needs a percent", "widget": {"title": "Count", "slug": "c", "template": "stat", "fields": {"title": "Count", "value": 3, "unit": "green"},
     "visual": {"chart": "ring"}}, "expect": {"title": "Count", "line": "3 green"}},
    {"name": "visual chart on raw html draws nothing", "widget": {"title": "Count", "slug": "c", "template": None, "fields": None, "data": {"n": 1},
     "visual": {"chart": "ring"}}, "expect": {"title": "Count", "line": ""}},
    {"name": "visual icon on raw html", "widget": {"title": "Count", "slug": "c", "template": None, "fields": None, "data": {"n": 1},
     "visual": {"icon": "🔢"}}, "expect": {"title": "Count", "line": ""}},
    {"name": "visual unknown kind draws nothing", "widget": {"title": "W", "slug": "w", "template": "stat", "fields": {"title": "W", "value": 1},
     "visual": {"image": "https://example.com/a.png"}}, "expect": {"title": "W", "line": "1"}},
    {"name": "visual chart from mirrored data", "widget": {"title": "Load", "slug": "l", "template": "progress", "fields": None, "data": {"title": "Загрузка", "percent": 25},
     "visual": {"chart": "ring"}}, "expect": {"title": "Загрузка", "line": "25%"}},
]


def generate(root: dict, table: dict | None) -> dict:
    if table is not None:
        root["widths"] = {
            "about": "Per character, the wider of SF Pro Bold 15 pt (iOS: UIKit's NSString size, tracking included) and Roboto "
                     "Medium 15 dp (Android's bold, assets/fonts/rmedium.ttf advances), in 1/1000 em, rounded up. Outside "
                     "the table: zero-width marks (U+0300-036F, 200B-200F, 2060-2064, FE00-FE0F, 1F3FB-1F3FF, E0000-E007F) 0; "
                     "emoji (U+1F000-1FAFF, 2600-27BF, 2B00-2BFF) 1400; anything else 1000. Code points, not graphemes.",
            "chars": "".join(table["chars"]),
            "em": table["table"],
        }
    widths = Widths(root["widths"])
    names = {c["name"] for c in root["cases"]}
    for case in NEW_CASES:
        if case["name"] not in names:
            root["cases"].append(json.loads(json.dumps(case)))
    for case in root["cases"]:
        w, x = case["widget"], case["expect"]
        headline = x["line"] or x["title"]
        x["units"] = widths.units(headline)
        vis = visual(w)
        x["visual"] = vis
        x["span_402"] = "half" if fits_half(widths, headline, 378, vis is not None) else "full"
    root["fit"] = [{"name": note, "text": text, "grid": grid, "visual": vis, "units": widths.units(text),
                    "half_text": half_text(grid, vis), "span": "half" if fits_half(widths, text, grid, vis) else "full"}
                   for text, grid, vis, note in FIT]
    root["grid"] = []
    for name, spans, grid in GRID:
        f, h = frames(spans, grid)
        root["grid"].append({"name": name, "spans": spans, "grid": grid, "frames": f, "height": h})
    root["about"] = (
        "The Hub's compact card (docs/relay-nav-activity-hub.md §5.2), the same on iOS (RelayHubCardContent, "
        "RelayHubCardFit, RelayHubInlineMetrics; HubInlineTests) and Android (HubTemplate.compactLine, HubCardFit, "
        "HubCardVisual, HubCardGrid; HubCompactLinesVectorsTest). cases: a widget's card title, its one value line "
        "(\"\" is the title alone, drawn in the value's style), the headline's width units, its visual, and its span on a "
        "402 pt phone (grid 378). widget.fields, widget.data and widget.visual are JSON objects (null: none). fit: the "
        "half/full decision; grid: the rows. Rules and the generator: card_vectors.py (do not edit the generated "
        "sections by hand).")
    return root


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--table")
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    root = load()
    before = json.dumps(root, ensure_ascii=False, indent=1)
    table = json.loads(Path(a.table).read_text(encoding="utf-8")) if a.table else None
    after = json.dumps(generate(root, table), ensure_ascii=False, indent=1) + "\n"
    if a.check:
        sys.exit(0 if before + "\n" == after else 1)
    VECTORS.write_text(after, encoding="utf-8")
    print(f"{VECTORS}: {len(root['cases'])} cases, {len(root['fit'])} fit, {len(root['grid'])} grid")


if __name__ == "__main__":
    main()
