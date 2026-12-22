"""`relay_app_log(app, live: true)` tells what the person's tile shows, also in the Apps drawer.

QA 2026-12-22 (rc-4 ff094a1635): with the cart's tile live on screen in the drawer (where a phone's Apps button leads),
the live view answered «none of its tiles is in the Apps tab on this phone»; on the full Apps tab it reported the tile."""
import json
import time

META = {
    "id": "apps/live-view-in-drawer",
    "title": "The bot's live view reports the tile the person sees in the Apps drawer",
    "spec": "docs/relay-agent-browser.md",
    "flows": [],
    "tags": ["hub", "apps", "drawer", "regression"],
    "bugs": ["APPS-003"],
    "surfaces": ["relay-tabbar-accessory"],
    "run_on": {"size": ["default", "small", "large"]},
}

SLUG = "drawer-cart-3"
TEXT = "Добавить в корзину"


def live_view(q, app):
    out = q.seed("ui", action="app_log", args={"app": app, "live": True, "last": 5}, timeout=40)
    result = out.get("result") or {}
    q.log("live view: %s" % json.dumps({k: result.get(k) for k in ("outcome", "tiles")}, ensure_ascii=False)[:400])
    return result


def run(q):
    q.seed("drawer_apps")
    q.seed("wait", seconds=3.0)
    q.launch(settle=5.0)
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    for _ in range(6):
        if q.find(TEXT, ocr="only"):
            break
        q.swipe("up", distance=0.25)
    q.see(TEXT, ocr="only", timeout=4)
    time.sleep(4.0)
    q.shot("tile-in-drawer")
    state = ((q.setup("nav", do="state").get("extra") or {}).get("drawer")) or {}
    key = next((t["key"] for t in state.get("tiles", []) if t.get("key", "").startswith("widget:" + SLUG)), None)
    q.check(bool(key), "the cart's tile is not in the drawer's tiles")
    result = live_view(q, key[len("widget:"):].split("/")[0])
    tiles = [t for t in result.get("tiles") or [] if t.get("on_screen")]
    q.check(bool(tiles), "the person sees the tile, the live view reports none: %s" % (result.get("outcome") or "")[:160])
    q.check(TEXT in (tiles[0].get("text") or ""), "the live view's text is not the tile's: %r" % tiles[0])
