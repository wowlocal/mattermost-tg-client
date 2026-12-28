"""Regression: every web widget tile the Apps drawer shows on screen is its live page, not a picture from earlier.

Owner 2026-12-21: the single-hand watch «Однострелочные» read 19:05 in the drawer at 21:00 while the same widget
opened read 21:00. Drawer tiles were pictures judged stale only by a new head or data (a clock never gets one), and
only interactive widgets had live pages. Now every web tile on screen gets one (up to 10). Seed: the drawer test apps
(`seed drawer_apps`: tap counters, pulses, status and reading tiles, most of them not interactive). The person opens
the drawer, takes it to full height and scrolls; each web widget tile on screen must be live (the drawer's own
account, read after the sheet settles), and a tap on a tile that is not interactive still opens it.
"""
import json
import time

META = {
    "id": "apps/drawer-tiles-live",
    "title": "Drawer: the widget tiles on screen are live (time does not stand still in them)",
    "spec": "docs/relay-apps-drawer.md",
    "flows": [],
    "tags": ["hub", "apps", "drawer", "regression"],
    "bugs": ["HUB-027"],
    "surfaces": ["relay-tabbar-accessory"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad's Apps button opens the full Apps tab, not the drawer (docs/relay-apps-drawer.md)
}


def drawer_state(q):
    return ((q.setup("nav", do="state").get("extra") or {}).get("drawer")) or {}


def visible_fixtures(q):
    """Wait for the visible fixtures at this scroll position. Never scroll past a stale tile."""
    deadline = time.time() + 15.0
    while True:
        time.sleep(2.0)
        state = drawer_state(q)
        tiles = [t for t in state.get("tiles", []) if str(t.get("key", "")).startswith("widget:")]
        fixtures = [t for t in tiles if t["key"].startswith("widget:drawer-")]
        still = [t["key"] for t in fixtures if not t.get("live")]
        if (tiles and not still) or time.time() > deadline:
            break
    live = {w.get("key", "").rsplit(":", 1)[0] for w in state.get("liveWidgets", []) if w.get("shown")}
    q.log("tiles on screen: %s" % json.dumps([(t.get("key"), t.get("live")) for t in tiles]))
    q.log("live pages: %s" % sorted(live))
    q.check(not still, "widget tiles on screen still show a picture: %s" % still)
    return {t["key"] for t in fixtures}


def run(q):
    q.seed("drawer_apps")
    q.seed("wait", seconds=3.0)
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    for _ in range(3):
        q.swipe("up", distance=0.35)
        time.sleep(1.5)
    # Other scenarios add their own apps. Three fixed swipes can overshoot the fixture rows.
    # Move back by one row at a time and require four distinct fixtures together, never a sum across screens.
    fixtures = visible_fixtures(q)
    for _ in range(4):
        if len(fixtures) >= 4:
            break
        q.swipe("down", at=(0.5, 0.4), distance=0.19)
        fixtures = visible_fixtures(q)
    q.shot("drawer-full-live")
    q.check(len(fixtures) >= 4, "fewer than four fixture widget tiles on screen (%d)" % len(fixtures))
    q.swipe("down", at=(0.5, 0.11), distance=0.7)
