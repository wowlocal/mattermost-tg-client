#!/usr/bin/env python3
"""Writes infra/relay-browser/relevance/vectors/tile-geometry.json: the Apps grid's tile geometry (docs/relay-apps-layout.md),
read by iOS (RelayAppsCore: RelayAppsGridMetrics, AppsLayoutTests) and Android (relay-agent GridPacker). This script is the
reference implementation; both clients must agree with it.

Units: pt (= dp). `content_width` is the grid's width (the view's width less a 20 pt gutter each side).

Metrics:  gutter 20, row gap 16, icon row 97 (icon and name). blocks of 4 columns: 1 under 700, else
          max(2, min(4, floor((w + 20) / 360))); used = min(w, blocks * 600 + (blocks - 1) * 20);
          columns = blocks * 4; column = floor((used - 20 * (columns - 1)) / columns * 2) / 2 (half points);
          span(n) = n * column + (n - 1) * 20; unit = span(2) (the S side).
Glass:    S unit x unit; M span(4) x unit; L span(4) x (2 * unit + 16). Square S, M about 2.1:1, two S stacked = L.
Packing:  first fit row by row in order over `columns` (S at an even column, M and L at a multiple of 4, icons anywhere);
          spans: icon 1x1, S 2x2, M 4x2, L 4x4.
Rows:     each packed row as tall as its tallest need: an icon 97, a widget (unit - 16) / 2; 16 between rows. A slot runs
          from its first row's top to its last row's bottom; a widget's glass sits at the slot's top (x centred: the
          slot is as wide as the glass).

    tools/relay-tile-geometry-vectors.py            # rewrite the fixture
    tools/relay-tile-geometry-vectors.py --check    # exit 1 when the file differs
"""
import json
import math
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "infra/relay-browser/relevance/vectors/tile-geometry.json")
GUTTER, ROW_GAP, ICON_ROW = 20.0, 16.0, 97.0
SPANS = {"icon": (1, 1), "s": (2, 2), "m": (4, 2), "l": (4, 4)}


def n(v):
    v = round(v + 0.0, 2)
    return int(v) if v == int(v) else v


def metrics(width):
    blocks = 1 if width < 700 else max(2, min(4, int(math.floor((width + GUTTER) / 360.0))))
    used = min(width, blocks * 600.0 + (blocks - 1) * GUTTER)
    columns = blocks * 4
    column = math.floor((used - GUTTER * (columns - 1)) / columns * 2.0) / 2.0
    span = lambda k: column * k + GUTTER * (k - 1)
    unit = span(2)
    return {"blocks": blocks, "used": used, "columns": columns, "column": column, "span": span, "unit": unit,
            "widget_row": (unit - ROW_GAP) / 2.0,
            "glass": {"s": (unit, unit), "m": (span(4), unit), "l": (span(4), 2 * unit + ROW_GAP)}}


def pack(spans, columns):
    occupied = []

    def free(c, r, w, h):
        if c + w > columns:
            return False
        for rr in range(r, r + h):
            if rr < len(occupied) and any(occupied[rr][cc] for cc in range(c, c + w)):
                return False
        return True

    out = []
    for w, h in spans:
        w = min(w, columns)
        step = 4 if w >= 4 else (2 if w >= 2 else 1)
        row = 0
        placed = None
        while placed is None:
            c = 0
            while c + w <= columns:
                if free(c, row, w, h):
                    placed = (c, row, w, h)
                    break
                c += step
            row += 1
        c, r, w, h = placed
        while len(occupied) < r + h:
            occupied.append([False] * columns)
        for rr in range(r, r + h):
            for cc in range(c, c + w):
                occupied[rr][cc] = True
        out.append(placed)
    return out


def layout(items, width):
    m = metrics(width)
    placements = pack([SPANS[i] for i in items], m["columns"])
    count = max((r + h for _, r, _, h in placements), default=0)
    heights = [0.0] * count
    for _, r, _, h in placements:
        need = ICON_ROW if h == 1 else m["widget_row"]
        for rr in range(r, r + h):
            heights[rr] = max(heights[rr], need)
    heights = [h or m["widget_row"] for h in heights]
    tops, y = [], 0.0
    for i, h in enumerate(heights):
        if i:
            y += ROW_GAP
        tops.append(y)
        y += h
    tiles = []
    for item, (c, r, w, h) in zip(items, placements):
        top = tops[r]
        bottom = tops[r + h - 1] + heights[r + h - 1]
        slot = [c * (m["column"] + GUTTER), top, m["span"](w), bottom - top]
        tile = {"item": item, "column": c, "row": r, "columns": w, "rows": h, "slot": [n(v) for v in slot]}
        if item != "icon":
            gw, gh = m["glass"][item]
            tile["glass"] = [n(slot[0]), n(top), n(gw), n(gh)]
        tiles.append(tile)
    return {"content_width": n(width), "columns": m["columns"], "items": items, "row_heights": [n(h) for h in heights],
            "row_tops": [n(t) for t in tops], "content_height": n(y), "tiles": tiles}


def build():
    widths = [
        ("iPhone SE / mini class (375)", 335.0),
        ("iPhone 18 Pro (402)", 362.0),
        ("iPhone Pro Max class (440)", 400.0),
        ("iPad mini portrait (744)", 704.0),
        ("iPad 11-inch portrait (834)", 794.0),
        ("a 1000 pt grid (tablet)", 1000.0),
        ("iPad 13-inch landscape (1366)", 1326.0),
    ]
    sizes = []
    for label, w in widths:
        m = metrics(w)
        sizes.append({"device": label, "content_width": n(w), "blocks": m["blocks"], "columns": m["columns"],
                      "column_width": n(m["column"]), "unit": n(m["unit"]), "widget_row_height": n(m["widget_row"]),
                      "s": [n(v) for v in m["glass"]["s"]], "m": [n(v) for v in m["glass"]["m"]],
                      "l": [n(v) for v in m["glass"]["l"]]})
    cases = [
        dict(name="widgets only", **layout(["s", "s", "m", "s", "s"], 362.0)),
        dict(name="S + four icons", **layout(["s", "icon", "icon", "icon", "icon"], 362.0)),
        dict(name="M + L", **layout(["m", "l", "s", "s"], 362.0)),
        dict(name="two S stacked beside an L (8 columns)", **layout(["l", "s", "s", "s", "s"], 800.0)),
        dict(name="tablet S + icons", **layout(["s", "icon", "icon", "icon", "icon", "icon", "icon", "icon", "icon"], 1000.0)),
    ]
    return {
        "about": "Apps grid tile geometry (tools/relay-tile-geometry-vectors.py; docs/relay-apps-layout.md). Units pt/dp. "
                 "S square (unit = 2 columns + gutter), M 4 columns x unit, L 4 columns x (2 unit + 16). Rows sized to "
                 "content: icon row 97, widget row (unit - 16) / 2, row gap 16; a glass sits at its slot's top.",
        "constants": {"gutter": n(GUTTER), "row_gap": n(ROW_GAP), "icon_row_height": n(ICON_ROW), "max_block_width": 600},
        "sizes": sizes,
        "packing": cases,
    }


def main():
    text = json.dumps(build(), indent=1) + "\n"
    if "--check" in sys.argv:
        current = open(OUT).read() if os.path.exists(OUT) else ""
        if current != text:
            print("tile-geometry.json differs: run tools/relay-tile-geometry-vectors.py")
            sys.exit(1)
        print("tile-geometry.json up to date")
        return
    with open(OUT, "w") as f:
        f.write(text)
    print("wrote", OUT)


if __name__ == "__main__":
    main()
