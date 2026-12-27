#!/usr/bin/env python3
"""Writes infra/relay-browser/relevance/vectors/apps-drawer.json: the Apps drawer's shared fixture
(docs/relay-apps-drawer.md), read by iOS (RelayAppsCore, AppsDrawerTests) and Android (relay-agent, AppsDrawerModel /
AppsDrawerDetents; synced by Tools/relay-relevance-sync.sh). This script is the reference implementation of the rules;
the two clients must agree with it.

Units: pt (= dp) and pt/s. y is the sheet's top edge from the window's top; velocity is signed, down positive.

Snaps:  fullY = safeTop + 8; halfHeight = clamp(contentHalf + safeBottom, 45%, 80% of height), 52% when contentHalf is
        null; halfY = max(fullY, height - halfHeight); closedY = height. singleDetent: half only (full = null);
        compactHeight: full only (half = null). Close threshold: lowest detent y + 25% of (height - that y).
        projected = y + v * 0.2; past the threshold -> closed, else the nearest detent; a release from full (any
        velocity) never closes when there is a half (half). Rubber band above the top detent only: x = top - y,
        shown = top - (1 - 1/(x*0.55/d + 1))*d,
        d = height.
Sections: the composed list in order (the Browser prepended when it has none and something is visible: the Apps tab
        always shows it, first unless placed); hiddenIcon / relevanceHidden items only through search; widgetOnly apps
        (no page) never through search. No query: suggested =
        the first 8 icons (apps and the Browser); the widgets (a widget's "size", default s) packed once, widget-only, in
        layout order with the tab's packer (4 columns; S 2x2, M 4x2, L 4x4; S at even columns, M/L at 0) and grouped in
        bands (runs of rows no widget spans out of); topWidgets = whole bands from the first until they hold >= 2
        widgets, moreWidgets = the rest (each in layout order); allApps = the rest of the icons; counts of visible
        items; hint unless singleDetent (<= 8 icons and moreWidgets empty); empty = nothing visible.
        Query (trimmed, case-insensitive substring): apps only (icons by name, hidden included; no widgets);
        suggested/topWidgets/moreWidgets empty, appCount = matches, widgetCount 0, hint null, singleDetent false,
        empty = no match. searchable (the search field shows at full) = visible icons >= search_min_apps (17: more
        than four rows), the same with or without a query.

    tools/relay-apps-drawer-vectors.py            # rewrite the fixture
    tools/relay-apps-drawer-vectors.py --check    # exit 1 when the file differs
"""
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "infra/relay-browser/relevance/vectors/apps-drawer.json")


def r2(v):
    return None if v is None else round(v + 0.0, 2)


# Detents.

def detents(height, safe_top, safe_bottom, content_half, compact=False, single=False):
    full = safe_top + 8.0
    if compact:
        return {"full": full, "half": None, "closed": height}
    if content_half is None:
        half_height = height * 0.52
    else:
        # 45-62% by content; past 62% the cap widens to fit the first widget row, up to 80% (a clamp to 45-80%).
        half_height = min(height * 0.80, max(height * 0.45, content_half + safe_bottom))
    half = max(full, height - half_height)
    return {"full": None if single else full, "half": half, "closed": height}


def target(d, frm, y, v):
    open_ = [(k, d[k]) for k in ("full", "half") if d[k] is not None]
    lowest = d["half"] if d["half"] is not None else d["full"]
    threshold = lowest + (d["closed"] - lowest) * 0.25
    projected = y + v * 0.2
    if projected > threshold:
        t = "closed"
    else:
        t = min(open_, key=lambda kv: abs(kv[1] - projected))[0]
    if frm == "full" and t == "closed" and d["half"] is not None and d["full"] is not None:
        t = "half"
    return t


def rubber(d, y):
    top = d["full"] if d["full"] is not None else d["half"]
    if y >= top:
        return y
    x = top - y
    h = d["closed"]
    return top - (1.0 - 1.0 / (x * 0.55 / h + 1.0)) * h


def snap(name, height, safe_top, safe_bottom, content_half, cases, rubbers, compact=False, single=False):
    d = detents(height, safe_top, safe_bottom, content_half, compact, single)
    out = {"name": name, "height": height, "safeTop": safe_top, "safeBottom": safe_bottom, "contentHalf": content_half}
    if compact:
        out["compactHeight"] = True
    if single:
        out["singleDetent"] = True
    out["expect"] = {k: r2(v) for k, v in d.items()}
    resolved = []
    for frm, y, v in cases:
        y = d[y] + 0.0 if isinstance(y, str) else y
        resolved.append({"from": frm, "y": r2(y), "velocity": v, "target": target(d, frm, y, v)})
    out["cases"] = resolved
    out["rubber"] = [{"y": y, "expect": r2(rubber(d, y))} for y in rubbers]
    return out


SNAPS = [
    # iPhone 17 Pro Max class: 956 tall, 62 status, 34 home; the drawer's content through the top widgets is 430 pt.
    snap("phone-content", 956.0, 62.0, 34.0, 430.0, [
        ("half", "half", 0.0),            # released where it is: stays
        ("half", "half", -1500.0),        # a flick up: full
        ("half", "half", -900.0),         # a gentle flick up projects nearer half: half
        ("half", 250.0, 0.0),             # dragged near full, slow: full
        ("half", 300.0, 0.0),             # still nearer half, slow: half
        ("half", 560.0, 0.0),             # a little above half: half
        ("half", 600.0, 900.0),           # a flick down from near half: closed
        ("half", 580.0, 0.0),             # just below half, slow: half
        ("half", 640.0, 0.0),             # past the threshold (half + 25%): closed
        ("half", 700.0, 0.0),             # past the threshold: closed
        ("full", "full", 0.0),            # stays
        ("full", 200.0, 3000.0),          # a hard flick down from full: half, never closed
        ("full", 760.0, 0.0),             # dragged from full past the close threshold, released still: half
        ("full", 300.0, 300.0),           # a slow drag down: nearest (half)
        ("full", 120.0, 300.0),           # a little below full, slow: full
        ("full", 100.0, -500.0),          # up: full
    ], [70.0, 40.0, 0.0, -200.0, 500.0]),
    # Tall content (an L in the first widget row): half follows it past 62%, up to 80%.
    snap("phone-tall-content", 956.0, 62.0, 34.0, 700.0, [
        ("half", "half", 0.0), ("half", "half", 1200.0), ("half", "half", -400.0),
    ], [60.0]),
    # Taller still: half clamps at 80%.
    snap("phone-clamped-content", 956.0, 62.0, 34.0, 900.0, [
        ("half", "half", 0.0), ("half", "half", 1200.0), ("half", "half", -400.0),
    ], [60.0]),
    # Short content: half clamps at 45%.
    snap("phone-short-content", 874.0, 62.0, 34.0, 200.0, [
        ("half", "half", 0.0), ("half", 500.0, 400.0), ("half", 300.0, -100.0),
    ], [30.0]),
    # Content unknown: 52%.
    snap("phone-fallback", 874.0, 62.0, 34.0, None, [
        ("half", "half", 0.0), ("half", 420.0, 0.0), ("half", 700.0, 0.0),
    ], [0.0]),
    # Everything fits: one detent (half), no full; a pull up rubber-bands from half.
    snap("phone-single-detent", 874.0, 62.0, 34.0, 380.0, [
        ("half", "half", 0.0), ("half", "half", -2000.0), ("half", 560.0, 0.0), ("half", 600.0, 0.0), ("half", 470.0, 800.0),
    ], [400.0, 200.0, 600.0], single=True),
    # Landscape phone: full only.
    snap("phone-compact-height", 402.0, 0.0, 21.0, 300.0, [
        ("full", "full", 0.0), ("full", 60.0, 0.0), ("full", 120.0, 0.0), ("full", 20.0, 600.0),
    ], [0.0, -50.0], compact=True),
]


# Sections.

def app(id_, name, hidden_icon=False, relevance_hidden=False, widget_only=False):
    item = {"key": "app:" + id_, "kind": "app", "name": name}
    if widget_only:
        item["widgetOnly"] = True
    if hidden_icon:
        item["hiddenIcon"] = True
    if relevance_hidden:
        item["relevanceHidden"] = True
    return item


def widget(app_id, w, name, app_name, relevance_hidden=False, size=None):
    item = {"key": "widget:%s/%s" % (app_id, w), "kind": "widget", "name": name, "app": app_name}
    if size:
        item["size"] = size
    if relevance_hidden:
        item["relevanceHidden"] = True
    return item


BROWSER = {"key": "browser", "kind": "browser", "name": "Browser"}


SEARCH_MIN_APPS = 17


COLUMNS = 4
SPANS = {"s": (2, 2), "m": (4, 2), "l": (4, 4)}


def pack(spans, columns):
    """RelayAppsGridPacker: first fit, row by row, in order; S starts at an even column, M and L at a multiple of 4."""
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
        w, h = min(w, columns), max(1, h)
        step = 4 if w >= 4 else (2 if w >= 2 else 1)
        row, placed = 0, None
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


def band_indices(widgets):
    """Each widget's band in the widget-only packing (runs of rows no widget spans out of), top first."""
    placed = pack([SPANS[w.get("size", "s")] for w in widgets], COLUMNS)
    ranges = []
    for lo, hi in sorted((p[1], p[1] + p[3]) for p in placed):
        if ranges and lo < ranges[-1][1]:
            ranges[-1] = (ranges[-1][0], max(ranges[-1][1], hi))
        else:
            ranges.append((lo, hi))
    return [next(i for i, (lo, hi) in enumerate(ranges) if lo <= p[1] < hi) for p in placed]


def top_bands(band_of):
    """Whole bands from the first until they hold at least 2 widgets."""
    count = 0
    for band in range(max(band_of) + 1 if band_of else 0):
        count += band_of.count(band)
        if count >= 2:
            return band + 1
    return max(band_of) + 1 if band_of else 0


def sections(items, query):
    q = (query or "").strip().lower()
    icon = lambda i: i["kind"] != "widget"
    is_visible = lambda i: not i.get("hiddenIcon") and not i.get("relevanceHidden")
    if not any(i["kind"] == "browser" for i in items) and any(is_visible(i) for i in items):
        items = [BROWSER] + items
    visible = [i for i in items if not i.get("hiddenIcon") and not i.get("relevanceHidden")]
    searchable = len([i for i in visible if icon(i)]) >= SEARCH_MIN_APPS
    if q:
        icons = [i for i in items if icon(i) and not i.get("widgetOnly") and q in i["name"].lower()]
        return {"suggested": [], "topWidgets": [], "allApps": [i["key"] for i in icons], "moreWidgets": [],
                "appCount": len(icons), "widgetCount": 0, "hint": None, "singleDetent": False,
                "empty": not icons, "searchable": searchable}
    icons = [i for i in visible if icon(i)]
    widgets = [i for i in visible if not icon(i)]
    band_of = band_indices(widgets)
    top = top_bands(band_of)
    top_widgets = [w for w, b in zip(widgets, band_of) if b < top]
    more = [w for w, b in zip(widgets, band_of) if b >= top]
    single = len(icons) <= 8 and not more
    return {"suggested": [i["key"] for i in icons[:8]], "topWidgets": [i["key"] for i in top_widgets],
            "allApps": [i["key"] for i in icons[8:]], "moreWidgets": [i["key"] for i in more],
            "appCount": len(icons), "widgetCount": len(widgets),
            "hint": None if single else "Pull up for all %d apps and %d widgets" % (len(icons), len(widgets)),
            "singleDetent": single, "empty": not visible, "searchable": searchable}


NAMES = ["Deploys", "Standup", "Budget", "Plant Care", "Coffee", "Water", "GitHub PRs", "Weather", "Trip", "Parcel",
         "Meds", "Recipes", "Habits", "Reader", "Notes", "Gym", "Calendar", "Music", "Podcasts", "Flights", "Home",
         "Crypto", "Car"]
APPS = [app(n.lower().replace(" ", "-"), n) for n in NAMES]
WIDGETS = [
    widget("deploys", "today", "Deploys today", "Deploys"),
    widget("budget", "month", "December", "Budget"),
    widget("water", "glasses", "Water today", "Water"),
    widget("parcel", "eta", "Arriving", "Parcel"),
    widget("plant-care", "due", "To water", "Plant Care"),
    widget("weather", "now", "Now", "Weather"),
]

# The mock's 24 apps (the Browser 4th) and 6 widgets, widgets interleaved as a composed list does; plus what only search
# finds.
MOCK = [WIDGETS[0], APPS[0], APPS[1], APPS[2], BROWSER, WIDGETS[1], APPS[3], APPS[4], APPS[5], APPS[6], WIDGETS[2]] \
    + APPS[7:15] + [WIDGETS[3]] + APPS[15:] + [WIDGETS[4], WIDGETS[5],
    app("secret-diary", "Secret Diary", hidden_icon=True), app("tax-season", "Tax Season", relevance_hidden=True),
    widget("weather", "rain", "Rain radar", "Weather", relevance_hidden=True)]


def section(name, items, query=None):
    out = {"name": name, "items": items}
    if query is not None:
        out["query"] = query
    out["expect"] = sections(items, query)
    return out


SECTIONS = [
    section("mock-24-apps-6-widgets", MOCK),
    section("fits-at-half", [APPS[0], WIDGETS[0], APPS[1], APPS[2], BROWSER, WIDGETS[1], APPS[3]]),
    section("exactly-8-icons-2-widgets", APPS[:7] + [BROWSER] + WIDGETS[:2]),
    section("nine-icons", APPS[:9]),
    section("three-widgets-no-icons", WIDGETS[:3]),
    section("empty", []),
    section("only-hidden", [app("secret-diary", "Secret Diary", hidden_icon=True)]),
    section("search-name", MOCK, "co"),
    section("search-apps-only-no-widgets", MOCK, "  WEATHER "),
    section("search-hidden-icon", MOCK, "diary"),
    section("search-relevance-hidden", MOCK, "tax"),
    section("search-no-match", MOCK, "zzz"),
    section("search-browser", MOCK, "brow"),
    # The search field: 16 visible apps no, 17 yes; a relevance-hidden 17th does not count.
    section("search-16-apps", APPS[:15] + [BROWSER] + WIDGETS[:3]),
    section("search-17-apps", APPS[:16] + [BROWSER] + WIDGETS[:3]),
    # A widget-only app (no page) is not listed by search; the Browser goes first when the list does not place it.
    section("search-skips-widget-only", APPS[:3] + [BROWSER, app("quiet-notes", "Quiet Notes", widget_only=True), app("quiet-hours", "Quiet Hours")], "quiet"),
    section("browser-first-when-missing", APPS[:4] + WIDGETS[:1]),
    # Widgets at their sizes (a widget's "size", default s): all widgets packed once, widget-only, in layout order with
    # the tab's packer (4 columns); Top = whole bands from the first until they hold >= 2 widgets; More = the rest.
    section("bands-m-s-s-l", APPS[:2] + [widget("parcel", "track", "Tracking", "Parcel", size="m"), widget("lights", "tree", "Tree", "Lights"),
                                         widget("water", "glasses", "Water today", "Water"), widget("inbox", "list", "Inbox", "Inbox", size="l")]),
    section("bands-m-s-fits", APPS[:2] + [widget("parcel", "track", "Tracking", "Parcel", size="m"), widget("lights", "tree", "Tree", "Lights")]),
    section("bands-l-first", APPS[:3] + [widget("inbox", "list", "Inbox", "Inbox", size="l"), widget("parcel", "track", "Tracking", "Parcel", size="m"),
                                         widget("lights", "tree", "Tree", "Lights")]),
    section("bands-s-backfills-beside-s", APPS[:2] + [widget("lights", "tree", "Tree", "Lights"), widget("parcel", "track", "Tracking", "Parcel", size="m"),
                                                      widget("water", "glasses", "Water today", "Water"), widget("weather", "now", "Now", "Weather")]),
    section("bands-single-m", APPS[:2] + [widget("parcel", "track", "Tracking", "Parcel", size="m")]),
    section("search-16-apps-plus-hidden", APPS[:15] + [BROWSER, app("tax-season", "Tax Season", relevance_hidden=True), app("secret-diary", "Secret Diary", hidden_icon=True)]),
]


def main():
    data = {
        "about": "Apps drawer (docs/relay-apps-drawer.md): sections and snaps, written by tools/relay-apps-drawer-vectors.py "
                 "(the reference rules are in its docstring). pt = dp; velocity pt/s, down positive; y = the sheet's top "
                 "from the window's top. Compare numbers within 0.01.",
        "search_min_apps": SEARCH_MIN_APPS,
        "columns": COLUMNS,
        "sections": SECTIONS,
        "snaps": SNAPS,
    }
    text = json.dumps(data, indent=1, ensure_ascii=False) + "\n"
    if "--check" in sys.argv:
        with open(OUT) as f:
            same = f.read() == text
        print("apps-drawer.json is %s" % ("current" if same else "out of date"))
        sys.exit(0 if same else 1)
    with open(OUT, "w") as f:
        f.write(text)
    print("wrote", os.path.relpath(OUT, ROOT), "-", len(SECTIONS), "sections,", sum(len(s["cases"]) for s in SNAPS), "snap cases")


if __name__ == "__main__":
    main()
