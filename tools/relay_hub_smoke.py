#!/usr/bin/env python3
"""Smoke check of the Hub on iOS (docs/relay-nav-activity-hub.md §5), no model: a scripted bot places widgets through
the plugin's REST routes (§5.5, plugin 0.13.0), and the person's side is driven on a simulator with real touches
(AXe swipes for the pulls, taps and long presses for the menus) and the debug remote (`hub do=…`) for state.

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \\
    tools/relay_hub_smoke.py --udid <sim> --user <person id> --channel <the bot's DM with the person> --shots DIR

AXe: --axe <binary> or the AXE environment variable (tools/relay-axe.py finds it the same way). Without AXe the
gestures fall back to the debug remote and the checks say so.

Cases:
  1. the plugin has the `hub` feature and the device sees it (hub do=pull → feature on)
  2. the bot places three widgets (a `stat` template, a raw html counter that reads publicData, a wide one linking a
     URL); the device lists them with their html; the title hint shows on the chat list
  3. pull on the chat list (AXe swipe past 70 pt): the panel opens; pictures first, live views once settled; a tap
     on the dim closes it
  4. pull on the Apps tab: the panel opens (centred, ≤ 640 pt); a swipe up closes it
  5. a data update (PATCH data) reaches the open panel live: the tile's live view gets the new publicData without a
     restart (same live view, newer data_rev), and the picture after it is taken again
  6. Move to Top (the tile's menu): the tile is first, kept in layout.json order
  7. Size ▸ Wide: the tile becomes m (362 pt wide on a 402 pt phone)
  8. Remove: the widget goes here and on the server (the bot's list shows it in `removed`)
  9. Mute <bot>: its widgets hide, the footer says "1 bot muted · Unmute", the server says muted; Unmute brings
     them back
 10. a tile tap opens the bot's chat (link {chat: true}); the panel is gone
 11. hub_snapshot (the bot's command): one PNG of its widgets, rendered offscreen
 12. a tab change while the Hub is open closes it (runs before 11)
--inline also runs 18: option B (a long value takes the row, one line; short cards 2-up, order kept) and the bot's
visual (icon, ring, spark, bars, none; no avatar; the menu names the bot), light and dark, band and panel.
Screenshots, the snapshot PNG and checks.json go to --shots. The bot's smoke widgets are removed at the end
(--keep leaves them).
"""
import argparse
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
PLUGIN = "/plugins/org.relaychat.browser"
SLUGS = ["smoke-stat", "smoke-count", "smoke-wide"]
checks = []


def check(name, ok, detail=""):
    checks.append({"name": name, "ok": bool(ok), "detail": str(detail)[:600]})
    print(("PASS " if ok else "FAIL ") + name + (f"  ({str(detail)[:240]})" if detail and not ok else ""))
    return ok


def note(text):
    print("  " + text)


# MARK: the bot's side (REST)

def http(base, token, method, path, body=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base.rstrip("/") + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            try:
                return r.status, (json.loads(raw) if raw else {})
            except ValueError:
                return r.status, {"raw": raw[:400].decode(errors="replace")}
    except urllib.error.HTTPError as e:
        raw = e.read() or b"{}"
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"raw": raw[:300].decode(errors="replace")}
    except Exception as e:  # noqa: BLE001
        return 0, {"error": "request_failed", "detail": str(e)[:200]}


# A raw Telegram-format widget (profile 1): draws publicData {n, label} and redraws on publicDataChanged.
COUNT_HTML = """<!doctype html><style>body{margin:0;padding:12px 14px;font:600 13px -apple-system,system-ui;
color:var(--tg-theme-text-color)}#n{font-size:34px;line-height:40px;color:var(--tg-theme-accent-text-color)}
#l{color:var(--tg-theme-hint-color)}</style><div id=l>Count</div><div id=n>…</div><script>
const TW=window.TelegramWidget;function st(){try{return JSON.parse(TW&&TW.publicData)||{}}catch(e){return{}}}
function render(){const s=st();document.getElementById('n').textContent=(s.n===undefined?'?':s.n);
document.getElementById('l').textContent=s.label||'Count'}
if(TW){TW.onEvent('publicDataChanged',render)}render();TW&&TW.ready()</script>"""

# What Hermes renders for a `stat` template (reads publicData, which mirrors fields).
STAT_HTML = """<!doctype html><style>body{margin:0;padding:12px 14px;font:600 13px -apple-system,system-ui;
color:var(--tg-theme-text-color)}#v{font-size:30px;line-height:36px}#c{color:var(--tg-theme-hint-color);font-weight:400}
</style><div id=t></div><div id=v></div><div id=c></div><script>const TW=window.TelegramWidget;
function st(){try{return JSON.parse(TW&&TW.publicData)||{}}catch(e){return{}}}function render(){const s=st();
document.getElementById('t').textContent=s.title||'';document.getElementById('v').textContent=(s.value||'')+(s.unit?' '+s.unit:'');
document.getElementById('c').textContent=s.caption||''}if(TW){TW.onEvent('publicDataChanged',render)}render();TW&&TW.ready()
</script>"""

WIDE_HTML = """<!doctype html><style>body{margin:0;padding:14px;font:600 15px -apple-system,system-ui;
color:var(--tg-theme-text-color)}small{display:block;color:var(--tg-theme-hint-color);font-weight:400;margin-top:6px}
</style><div id=t>Delivery</div><small id=s>…</small><script>const TW=window.TelegramWidget;
function st(){try{return JSON.parse(TW&&TW.publicData)||{}}catch(e){return{}}}function render(){const s=st();
document.getElementById('s').textContent=s.step||'on its way'}if(TW){TW.onEvent('publicDataChanged',render)}render();
TW&&TW.ready()</script>"""


class Bot:
    def __init__(self, base, token, user, channel):
        self.base, self.token, self.user, self.channel = base, token, user, channel
        status, me = http(base, token, "GET", "/api/v4/users/me")
        self.id = me.get("id", "") if status == 200 else ""
        self.username = me.get("username", "")

    def post(self, slug, **fields):
        body = {"user_id": self.user, "channel_id": self.channel, "slug": slug, "after_removal": True}
        body.update(fields)
        return http(self.base, self.token, "POST", PLUGIN + "/v1/hub/widgets", body)

    def patch(self, slug, **fields):
        body = {"user_id": self.user, "channel_id": self.channel}
        body.update(fields)
        return http(self.base, self.token, "PATCH", PLUGIN + f"/v1/hub/widgets/{slug}", body)

    def delete(self, slug):
        return http(self.base, self.token, "DELETE", PLUGIN + f"/v1/hub/widgets/{slug}?user_id={self.user}&channel_id={self.channel}")

    def hub(self):
        return http(self.base, self.token, "GET", PLUGIN + f"/v1/hub?user_id={self.user}&channel_id={self.channel}")

    def config(self):
        return http(self.base, self.token, "GET", PLUGIN + "/v2/config")

    def command(self, action, args, timeout=90):
        """A v2 device command (as relay-agent-browser-smoke.py's)."""
        cid = str(uuid.uuid4())
        body = {"id": cid, "user_id": self.user, "channel_id": self.channel, "action": action, "args": args, "timeout_ms": timeout * 1000}
        started = time.time()
        status, view = http(self.base, self.token, "POST", PLUGIN + "/v2/commands?wait=20", body)
        while status in (0, 202) or status >= 500:
            if time.time() - started > timeout + 30:
                break
            if status != 202:
                time.sleep(1.0)
                status, view = http(self.base, self.token, "POST", PLUGIN + "/v2/commands?wait=20", body)
            else:
                status, view = http(self.base, self.token, "GET", PLUGIN + f"/v2/commands/{cid}?wait=20")
        if status == 200 and view.get("state") == "done":
            return dict(view.get("result") or {})
        out = dict(view)
        out.setdefault("ok", False)
        out["http"] = status
        return out


# MARK: the person's side (simulator)

class Device:
    def __init__(self, udid, shots, axe):
        self.udid, self.shots, self.axe = udid, Path(shots), axe
        self.shots.mkdir(parents=True, exist_ok=True)
        self.n = 0

    def hub(self, what, **kw):
        """`hub do=<what>`: (ok, state, error)."""
        argv = [sys.executable, str(TOOLS / "relay-remote.py"), self.udid, "hub", "do=" + what] + [f"{k}={v}" for k, v in kw.items()]
        env = dict(os.environ, RELAY_REMOTE_TIMEOUT=os.environ.get("RELAY_REMOTE_TIMEOUT", "30"))
        out = subprocess.run(argv, capture_output=True, text=True, env=env)
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return False, {}, (out.stderr.strip() or out.stdout.strip())[:300]
        return bool(result.get("ok")), result.get("extra", {}) or {}, result.get("error")

    def state(self):
        return self.hub("state")[1]

    def shot(self, name):
        self.n += 1
        path = self.shots / f"{self.n:02d}-{name}.png"
        subprocess.run(["xcrun", "simctl", "io", self.udid, "screenshot", str(path)], capture_output=True)
        note(f"screenshot {path}")
        return str(path)

    def axe_cmd(self, *argv):
        if not self.axe:
            return False
        env = dict(os.environ, AXE=self.axe)
        out = subprocess.run([sys.executable, str(TOOLS / "relay-axe.py"), self.udid] + [str(a) for a in argv], capture_output=True, text=True, env=env)
        if out.returncode != 0:
            note(f"axe {' '.join(str(a) for a in argv)}: {(out.stderr or out.stdout).strip()[:200]}")
        return out.returncode == 0

    def swipe(self, x1, y1, x2, y2, duration=0.9):
        return self.axe_cmd("swipe", int(x1), int(y1), int(x2), int(y2), "--duration", duration)

    def tap_xy(self, x, y):
        return self.axe_cmd("tap-xy", int(x), int(y))

    def hold_xy(self, x, y, seconds=1.2):
        ok = self.axe_cmd("tap-xy", int(x), int(y), "--hold", seconds)
        time.sleep(1.0)
        return ok

    def tap_text(self, text, timeout=4):
        return self.axe_cmd("wait-text", text, "--timeout", timeout) and self.axe_cmd("tap-text", text)

    def menu(self, tile, *items):
        """A tile's real long-press menu, then its items in turn (a submenu's title, then its item)."""
        center = (tile or {}).get("center")
        if not (self.axe and center):
            return False
        # Let the panel settle (a rebuild after a data tick moves tiles), then read the tile's place again.
        time.sleep(1.0)
        fresh = tile_of(self.state(), tile.get("id")) if tile.get("id") else None
        center = (fresh or tile).get("center") or center
        if not self.hold_xy(center["x"], center["y"]):
            return False
        for item in items:
            if not self.tap_text(item):
                self.axe_cmd("key", "escape")
                return False
            time.sleep(0.6)
        return True


def wait(fn, timeout=12.0, step=0.5):
    deadline = time.time() + timeout
    value = fn()
    while not value and time.time() < deadline:
        time.sleep(step)
        value = fn()
    return value


def widget_of(state, slug):
    for w in (state.get("store") or {}).get("widgets", []):
        if w.get("slug") == slug:
            return w
    return None


def tile_of(state, wid):
    for t in ((state.get("panel") or {}).get("tiles") or []):
        if t.get("id") == wid:
            return t
    return None


def live_of(state, wid):
    for entry in (state.get("widget_host") or {}).get("live", []):
        if entry.get("id") == wid:
            return entry
    return None


def pull_open(dev, surface):
    """A real pull on the surface on screen: from below its navigation bar, down 260 pt, slowly."""
    state = dev.state()
    width = (state.get("window") or {}).get("width") or 402
    hint = (state.get("hint") or {}).get("frame") if isinstance(state.get("hint"), dict) else None
    start_y = (hint["y"] + 170) if hint else 260
    if not dev.axe:
        note(f"no AXe: the {surface} pull is replaced by hub do=open")
        dev.hub("open")
        return dev.state(), False
    x = width / 2
    chat_list = state.get("chat_list") or {}
    if surface == "chat list" and chat_list.get("column"):
        # The chat list's column (iPad: the list beside the chat): pull inside it, below its bar.
        column = chat_list["column"]
        x = column["x"] + column["width"] / 2
        start_y = chat_list["top"] + 120
    dev.swipe(x, start_y, x, start_y + 260, duration=1.0)
    wait(lambda: ((dev.state().get("panel") or {}).get("phase") == "open"), timeout=4.0)
    state = dev.state()
    if (state.get("panel") or {}).get("phase") != "open":
        note("pull did not open; surfaces: " + json.dumps((state.get("surfaces") or [])[-6:]))
    return state, True


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--shots", required=True, help="directory for screenshots, the snapshot PNG and checks.json")
    ap.add_argument("--user", default=os.environ.get("RELAY_HUB_PERSON_ID"), help="the person's user id")
    ap.add_argument("--channel", default=os.environ.get("RELAY_HUB_CHANNEL"), help="the bot's DM with the person")
    ap.add_argument("--axe", default=os.environ.get("AXE"), help="AXe binary (real touches)")
    ap.add_argument("--folder", default="Engineering", help="--inline: a folder tab other than All on the person's chat list (the panel case)")
    ap.add_argument("--dark-shots", action="store_true", help="--inline: a dark-theme shot of the open band too")
    ap.add_argument("--keep", action="store_true", help="leave the smoke widgets in the person's Hub")
    ap.add_argument("--inline", action="store_true", help="the chat list's inline Hub (docs §5.1, redesigned after TestFlight 32304): real pulls, cards, menu, empty Hub; runs instead of cases 1-12")
    ap.add_argument("--relevance-hub", action="store_true", help="the relevance case set on the Hub (catalog scenario 25, the Hub day, with the engine's set-now); runs instead of cases 1-12")
    a = ap.parse_args()
    if not (a.user and a.channel):
        ap.error("--user and --channel are needed (or RELAY_HUB_PERSON_ID / RELAY_HUB_CHANNEL)")
    base, token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
    bot = Bot(base, token, a.user, a.channel)
    dev = Device(a.udid, a.shots, a.axe)
    if not bot.id:
        sys.exit("the bot token does not work (GET /api/v4/users/me)")
    hub_bot = Path("/Users/michael/Developer/relay-calls-integration/ios-nav/tools/relay-hub-bot.py")
    if hub_bot.exists():
        note(f"the server agent's scripted bot exists ({hub_bot}); this smoke posts through the REST routes itself")

    if a.relevance_hub:
        relevance_hub_cases(a, bot, dev)
        finish(a)
        return
    if a.inline:
        inline_cases(a, bot, dev)
        finish(a)
        return

    # 1. The feature.
    status, config = bot.config()
    check("1. the plugin lists the hub feature in /v2/config", status == 200 and "hub" in (config.get("features") or []), config.get("features"))
    dev.hub("unmute", bot=bot.id)
    # The person's Hub may hold other widgets of the bot: a budget roomy enough that every smoke tile shows (relevance
    # composes into 6 units on a phone; the device's own budget comes back with the next launch).
    dev.hub("capacity", value=12)
    ok, state, err = dev.hub("pull")
    check("1. the device sees the hub feature", (state.get("store") or {}).get("feature") == "on", err or (state.get("store") or {}).get("feature"))

    # 2. The bot places widgets.
    for slug in SLUGS:
        bot.delete(slug)
    posted = [
        # A template widget sends fields only: the plugin mirrors them into its data (publicData).
        bot.post("smoke-stat", title="Build", template="stat", fields={"title": "Build", "value": "42", "unit": "%", "caption": "smoke"},
                 html=STAT_HTML, size="s", sizes=["s", "m"], stale_after=3600),
        bot.post("smoke-count", title="Count", html=COUNT_HTML, data={"n": 1, "label": "Count"}, size="s", sizes=["s", "m"], link={"chat": True}),
        bot.post("smoke-wide", title="Delivery", html=WIDE_HTML, data={"step": "packed"}, size="m", sizes=["m"], link={"url": "https://example.com"}, expires_in=3600),
    ]
    check("2. the bot's three posts are accepted", all(s == 200 and b.get("ok", True) for s, b in posted), [(s, b) for s, b in posted])
    ids = {slug: f"{bot.id}.{slug}" for slug in SLUGS}
    listed = wait(lambda: all(widget_of(dev.hub("pull")[1], s) for s in SLUGS), timeout=20)
    state = dev.state()
    check("2. the device lists the three widgets", listed, [w.get("slug") for w in (state.get("store") or {}).get("widgets", [])])
    check("2. their html is fetched by html_rev", all((widget_of(state, s) or {}).get("html_cached") for s in SLUGS), [(s, (widget_of(state, s) or {}).get("html_cached")) for s in SLUGS])
    check("2. the stat widget's publicData is its fields", ((widget_of(state, "smoke-stat") or {}).get("public_data_bytes") or -1) > 0)
    dev.hub("tab", value="chats")
    hint = wait(lambda: isinstance(dev.state().get("hint"), dict), timeout=8)
    check("2. the chat list's title hint shows", hint, (dev.state().get("surfaces") or [])[-6:])
    dev.shot("chat-list-hint")

    # 3. Pull on the chat list.
    state, real = pull_open(dev, "chat list")
    dev.shot("chat-list-pulled")
    panel = state.get("panel") or {}
    check("3. a pull past 70 pt opens the Hub on the chat list" + ("" if real else " (debug open: no AXe)"), panel.get("phase") == "open", (panel.get("phase"), (state.get("surfaces") or [])[-6:]))
    live = wait(lambda: all((tile_of(dev.state(), ids[s]) or {}).get("live_drawn") for s in SLUGS), timeout=6)
    state = dev.state()
    check("3. the settled panel runs the tiles live (≤ 8)", live and len((state.get("widget_host") or {}).get("live", [])) <= 8, [(t.get("id"), t.get("live"), t.get("live_drawn"), t.get("fallback")) for t in (state.get("panel") or {}).get("tiles", [])])
    dev.shot("chat-list-open-live")
    window = state.get("window") or {}
    sheet = (state.get("panel") or {}).get("sheet") or {}
    if dev.axe:
        # The dim, clear of the sheet and of the tab bar (a phone's floating bar is drawn over the dim): below the
        # sheet when there is room above the bar, else above the sheet (over the dimmed folder tabs).
        height = window.get("height") or 874
        sheet_top = sheet.get("y", 200) if sheet else 200
        sheet_bottom = (sheet_top + sheet.get("height", 300)) if sheet else 500
        bar_top = height - 130
        if bar_top - sheet_bottom >= 80:
            y = (sheet_bottom + bar_top) / 2
        else:
            y = max(60, sheet_top - 40)
        note(f"dim tap at y {int(y)} (sheet {int(sheet_top)}-{int(sheet_bottom)}, window {int(height)})")
        dev.tap_xy((window.get("width") or 402) / 2, y)
    else:
        dev.hub("close")
    closed = wait(lambda: not dev.state().get("open"), timeout=4)
    check("3. a tap on the dim closes it", closed)
    state = dev.state()
    pictures = (state.get("widget_host") or {}).get("picture_files", [])
    check("3. pictures were kept for the next pull", len(pictures) >= 3, pictures)

    # 4. Pull on the Apps tab.
    dev.hub("tab", value="apps")
    time.sleep(1.0)
    state, real = pull_open(dev, "Apps tab")
    dev.shot("apps-pulled")
    panel = state.get("panel") or {}
    column = panel.get("column") or {}
    check("4. a pull opens the Hub on the Apps tab" + ("" if real else " (debug open: no AXe)"), panel.get("phase") == "open", panel.get("phase"))
    check("4. the panel is at most 640 pt wide", 0 < (column.get("width") or 0) <= 640, column)
    sheet = panel.get("sheet") or {}
    if dev.axe and sheet:
        x = sheet["x"] + sheet["width"] / 2
        dev.swipe(x, sheet["y"] + sheet["height"] - 30, x, sheet["y"] + 40, duration=0.25)
    else:
        dev.hub("close")
    closed = wait(lambda: not dev.state().get("open"), timeout=4)
    check("4. a swipe up closes it", closed)
    dev.hub("tab", value="chats")

    # 5. A data update, live.
    dev.hub("open")
    wait(lambda: (tile_of(dev.state(), ids["smoke-count"]) or {}).get("live_drawn"), timeout=6)
    before = live_of(dev.state(), ids["smoke-count"]) or {}
    made_before = (dev.state().get("widget_host") or {}).get("made")
    dev.shot("update-before")
    status, body = bot.patch("smoke-count", data={"n": 2, "label": "Count"})
    check("5. the bot's data update is accepted", status == 200, (status, body))
    updated = wait(lambda: (live_of(dev.state(), ids["smoke-count"]) or {}).get("data_rev", 0) > before.get("data_rev", 0), timeout=10)
    state = dev.state()
    after = live_of(state, ids["smoke-count"]) or {}
    check("5. the live tile gets the new data (hub_changed inline, no pull needed)", updated and '"n":2' in ((widget_of(state, "smoke-count") or {}).get("data") or ""), (before, after))
    check("5. without a restart (no live view made for it)", (state.get("widget_host") or {}).get("made") == made_before, ((state.get("widget_host") or {}).get("made"), made_before))
    time.sleep(1.0)
    dev.shot("update-after")

    # 6. Move to Top (the menu).
    target = ids["smoke-stat"]
    order = (dev.state().get("store") or {}).get("order", [])
    if order and order[0] == target:
        target = ids["smoke-count"]
    used_menu = False
    tile = tile_of(dev.state(), target) or {}
    if dev.axe and tile:
        used_menu = dev.menu(tile, "Move to Top")
    if not used_menu:
        dev.hub("move", id=target)
    moved = wait(lambda: ((dev.state().get("store") or {}).get("order") or [None])[0] == target, timeout=4)
    check("6. Move to Top puts the tile first" + ("" if used_menu else " (debug op)"), moved, (dev.state().get("store") or {}).get("order"))
    check("6. kept in the device's layout", target in (((dev.state().get("store") or {}).get("layout") or {}).get("order") or []))
    dev.shot("moved")

    # 7. Size ▸ Wide.
    target = ids["smoke-count"]
    used_menu = False
    tile = tile_of(dev.state(), target) or {}
    if dev.axe and tile:
        used_menu = dev.menu(tile, "Size", "Wide")
    if not used_menu:
        dev.hub("size", id=target, value="m")
    wide = wait(lambda: (tile_of(dev.state(), target) or {}).get("size") == "m", timeout=4)
    tile = tile_of(dev.state(), target) or {}
    check("7. Size ▸ Wide makes the tile m" + ("" if used_menu else " (debug op)"), wide, tile)
    panel_width = (((dev.state().get("panel") or {}).get("column") or {}).get("width") or (window.get("width") or 402))
    check("7. a wide tile spans the panel (its width less the 20 pt insets)", (tile.get("frame") or {}).get("width", 0) >= panel_width - 40 - 1, (tile.get("frame"), panel_width))
    dev.shot("wide")

    # 8. Remove.
    target = ids["smoke-wide"]
    used_menu = False
    tile = tile_of(dev.state(), target) or {}
    if dev.axe and tile:
        used_menu = dev.menu(tile, "Remove")
    if not used_menu:
        dev.hub("remove", id=target)
    gone = wait(lambda: (lambda st: bool(st.get("store")) and widget_of(st, "smoke-wide") is None)(dev.state()), timeout=6)
    check("8. Remove takes the widget off the device" + ("" if used_menu else " (debug op)"), gone)
    status, theirs = bot.hub()
    removed = theirs.get("removed") or []
    check("8. the server keeps a tombstone (the bot's list says removed)", "smoke-wide" in json.dumps(removed), (status, removed))
    status, again = bot.post("smoke-wide", title="Delivery", html=WIDE_HTML, data={"step": "again"}, size="m", after_removal=False)
    check("8. the bot's re-post without after_removal answers removed_by_person", status == 409 and "removed_by_person" in json.dumps(again), (status, again))
    dev.shot("removed")

    # 9. Mute and unmute.
    target = ids["smoke-stat"]
    used_menu = False
    tile = tile_of(dev.state(), target) or {}
    if dev.axe and tile:
        used_menu = dev.menu(tile, "Mute")
    if not used_menu:
        dev.hub("mute", bot=bot.id)
    muted = wait(lambda: any(m.get("bot") == bot.id for m in (dev.state().get("store") or {}).get("muted_bots", [])), timeout=6)
    state = dev.state()
    check("9. Mute hides the bot's widgets" + ("" if used_menu else " (debug op)"), muted and not any(t.get("bot") == bot.id for t in ((state.get("panel") or {}).get("tiles") or [])), (state.get("store") or {}).get("order"))
    footer = (state.get("panel") or {}).get("footer") or {}
    check("9. the footer offers Unmute", "muted · Unmute" in (footer.get("title") or ""), footer)
    status, theirs = bot.hub()
    check("9. the server says the bot is muted", theirs.get("muted") is True, (status, theirs.get("muted")))
    dev.shot("muted")
    used_menu = False
    if dev.axe and footer.get("center"):
        name = next((m.get("name") for m in (dev.state().get("store") or {}).get("muted_bots", []) if m.get("bot") == bot.id), bot.username)
        used_menu = dev.tap_xy(footer["center"]["x"], footer["center"]["y"]) and dev.tap_text(f"Unmute {name}")
    if not used_menu:
        dev.hub("unmute", bot=bot.id)
    unmuted = wait(lambda: not any(m.get("bot") == bot.id for m in (dev.state().get("store") or {}).get("muted_bots", [])), timeout=6)
    check("9. Unmute brings them back" + ("" if used_menu else " (debug op)"), unmuted and widget_of(dev.state(), "smoke-count") is not None)
    dev.shot("unmuted")

    # 10. A tile's tap opens the bot's chat.
    if not dev.state().get("open"):
        dev.hub("open")
    wait(lambda: tile_of(dev.state(), ids["smoke-count"]), timeout=4)
    tile = tile_of(dev.state(), ids["smoke-count"]) or {}
    if dev.axe and tile.get("center"):
        dev.tap_xy(tile["center"]["x"], tile["center"]["y"])
    else:
        dev.hub("tap", id=ids["smoke-count"])
    opened = wait(lambda: (dev.state().get("last_action") or {}).get("action") == "open_chat" and not dev.state().get("open"), timeout=6)
    check("10. a tile tap closes the Hub and opens the bot's chat", opened, dev.state().get("last_action"))
    time.sleep(1.0)
    dev.shot("tile-opened-chat")
    dev.hub("tab", value="chats")

    # 12. A tab change closes the Hub (the tab bar is above the dim on a phone): open, then select Apps.
    dev.hub("open")
    wait(lambda: (dev.state().get("panel") or {}).get("phase") == "open", timeout=4)
    dev.hub("tab", value="apps")
    closed = wait(lambda: not dev.state().get("open"), timeout=4)
    check("12. a tab change closes the Hub", closed, (dev.state().get("surfaces") or [])[-3:])
    dev.hub("tab", value="chats")

    # 11. hub_snapshot.
    result = bot.command("hub_snapshot", {"theme": "both"}, timeout=60)
    data = base64.b64decode(result.get("image_base64") or "")
    if data.startswith(b"\x89PNG"):
        path = Path(a.shots) / "hub_snapshot.png"
        path.write_bytes(data)
        note(f"hub_snapshot: {path}")
    check("11. hub_snapshot answers one PNG of the bot's widgets", result.get("ok") and data.startswith(b"\x89PNG"), {k: v for k, v in result.items() if k != "image_base64"})
    check("11. rendered on the phone, offscreen", result.get("rendered_on") == "phone" and not dev.state().get("open"), result.get("rendered_on"))

    if not a.keep:
        for slug in SLUGS:
            bot.delete(slug)
    finish(a)


# MARK: the chat list's inline Hub (docs §5.1)

INLINE_SLUGS = ["inline-stat", "inline-list", "inline-progress"]


def inline_of(state):
    return state.get("inline") or {}


def inline_card(state, wid):
    for t in inline_of(state).get("tiles") or []:
        if t.get("id") == wid:
            return t
    return None


def inline_cases(a, bot, dev):
    """The inline band with real touches: hidden at start; a pull reveals it, snapped open, with no panel over the
    list; two cards side by side; a data update reaches a card's line; a tap opens the link and folds the band; a hold
    opens the menu and Remove works; a swipe up hides it; an empty Hub: a pull opens nothing. Light and dark shots."""
    kept, others = set_aside(bot, dev)
    try:
        inline_run(a, bot, dev)
    finally:
        for slug in INLINE_SLUGS:
            if not a.keep:
                bot.delete(slug)
        restore(bot, dev, kept, others)


def inline_pull(dev, distance=230, up=False):
    state = dev.state()
    window = state.get("window") or {}
    width = window.get("width") or 402
    chat_list = state.get("chat_list") or {}
    top = chat_list.get("top") or 200
    x = width / 2
    if up:
        y = top + 380
        dev.swipe(x, y, x, y - distance, duration=0.5)
    else:
        y = top + 60
        dev.swipe(x, y, x, y + distance, duration=1.0)
    time.sleep(1.2)
    return dev.state()


def inline_run(a, bot, dev):
    status, config = bot.config()
    check("1. the plugin lists the hub feature", status == 200 and "hub" in (config.get("features") or []), config.get("features"))
    dev.hub("unmute", bot=bot.id)
    dev.hub("capacity", value=12)
    posted = [
        bot.post("inline-stat", title="Deploys", template="stat", fields={"title": "Deploys", "value": "3", "unit": "green", "tone": "ok"}, html=STAT_HTML, size="s", sizes=["s", "m"]),
        bot.post("inline-list", title="Builds", template="list", fields={"title": "Builds", "rows": [{"label": "Staging", "value": "412", "state": "ok"}, {"label": "Prod", "value": "409"}]}, html=STAT_HTML, size="s", sizes=["s", "m"]),
        bot.post("inline-progress", title="Parcel", template="progress", fields={"title": "Parcel", "steps": ["Packed", "Shipped", "Delivered"], "current": 1, "percent": 50}, html=STAT_HTML, size="s", sizes=["s", "m"], link={"chat": True}),
    ]
    check("2. the bot's three template widgets are accepted", all(s == 200 for s, _ in posted), posted)
    ids = {slug: f"{bot.id}.{slug}" for slug in INLINE_SLUGS}
    listed = wait(lambda: all(widget_of(dev.hub("pull")[1], s) for s in INLINE_SLUGS), timeout=20)
    check("2. the device lists them", listed)
    dev.hub("tab", value="chats")
    # The list at its top (a previous run may have left it scrolled): open (scrolls to the top), then close.
    dev.hub("inline-open")
    dev.hub("inline-close")
    time.sleep(1.0)
    state = dev.state()
    check("3. hidden at start (no band, no panel)", inline_of(state).get("phase") == "closed" and not state.get("panel"), (inline_of(state).get("phase"), inline_of(state).get("available")))
    check("3. the band is available on the main list", inline_of(state).get("available") is True, inline_of(state))
    dev.shot("inline-hidden")

    # A real pull: revealed 1:1, released past half: snapped open.
    state = inline_pull(dev)
    inline = inline_of(state)
    check("4. a pull reveals the band, snapped open", inline.get("phase") == "open" and abs((inline.get("reveal") or 0) - (inline.get("full_height") or -1)) < 1.5, (inline.get("phase"), inline.get("reveal"), inline.get("full_height")))
    check("4. no panel over the list (the band is inline)", (state.get("panel") or {}).get("surface") == "inline" and not (state.get("panel") or {}).get("sheet"), (state.get("panel") or {}).get("surface"))
    cards = inline.get("tiles") or []
    lines = {t.get("id"): t.get("card_value") for t in cards}
    check("5. the cards read the templates' lines", lines.get(ids["inline-stat"]) == "3 green" and lines.get(ids["inline-list"]) == "Staging · 412 +1" and lines.get(ids["inline-progress"]) == "Shipped · 50%", lines)
    rows = sorted({round(t["frame"]["y"]) for t in cards})
    pair = [t for t in cards if round(t["frame"]["y"]) == rows[0]] if rows else []
    check("5. two cards side by side, 56 pt tall", len(pair) == 2 and all(abs(t["frame"]["height"] - 56) < 1 for t in cards), [(t.get("id"), t.get("frame")) for t in cards])
    if len(cards) % 2 == 1:
        last = cards[-1]["frame"]
        check("5. the odd last card spans the row", last["width"] > pair[0]["frame"]["width"] * 1.8 if pair else False, last)
    dev.shot("inline-open")

    # A data update reaches the card's line.
    status, body = bot.patch("inline-stat", fields={"title": "Deploys", "value": "4", "unit": "green", "tone": "ok"})
    updated = wait(lambda: (inline_card(dev.state(), ids["inline-stat"]) or {}).get("card_value") == "4 green", timeout=12)
    check("6. a data update reaches the card's line", status == 200 and updated, (status, (inline_card(dev.state(), ids["inline-stat"]) or {}).get("card_value")))

    # A hold opens the menu; Remove works.
    card = inline_card(dev.state(), ids["inline-list"]) or {}
    used = False
    if dev.axe and card.get("center"):
        used = dev.hold_xy(card["center"]["x"], card["center"]["y"]) and dev.axe_cmd("wait-text", "Remove", "--timeout", 4)
        if used:
            dev.shot("inline-menu")
            used = dev.tap_text("Remove")
    ok, st, err = dev.hub("inline-menu", id=ids["inline-stat"])
    menu = st.get("menu") or []
    check("7. the card's menu: Move to Top or Always Show, Open Chat, Mute, Smart Hub, Remove", any(m in menu for m in ("Move to Top", "Always Show")) and any(m.startswith("Open Chat") for m in menu) and any(m.startswith("Mute") for m in menu) and "Remove" in menu, menu)
    if not used:
        dev.hub("remove", id=ids["inline-list"])
    gone = wait(lambda: widget_of(dev.state(), "inline-list") is None and inline_card(dev.state(), ids["inline-list"]) is None, timeout=8)
    check("7. a hold opens the menu and Remove takes the card" + ("" if used else " (debug op)"), gone)
    time.sleep(1.0)
    dev.shot("inline-removed")

    # A tap opens the link and folds the band.
    if not inline_of(dev.state()).get("phase") == "open":
        dev.hub("inline-open")
    card = inline_card(dev.state(), ids["inline-progress"]) or {}
    if dev.axe and card.get("center"):
        dev.tap_xy(card["center"]["x"], card["center"]["y"])
    else:
        dev.hub("tap", id=ids["inline-progress"])
    opened = wait(lambda: (dev.state().get("last_action") or {}).get("action") == "open_chat", timeout=6)
    check("8. a tap opens the widget's link (the bot's chat)", opened, dev.state().get("last_action"))
    time.sleep(1.0)
    dev.hub("tab", value="chats")
    time.sleep(1.0)
    check("8. the band folded on the way", inline_of(dev.state()).get("phase") == "closed", inline_of(dev.state()).get("phase"))

    # A swipe up hides it.
    dev.hub("inline-open")
    state = inline_pull(dev, distance=260, up=True)
    check("9. a swipe up hides the band", inline_of(state).get("phase") == "closed", (inline_of(state).get("phase"), inline_of(state).get("reveal")))
    dev.hub("inline-close")

    # A bot's out-of-range number (1e20) must not crash. This plugin refuses it (fields.percent is 0-100, current an
    # index): then the device keeps the last good fields and stays up; a server that let it through would make the
    # card read 100% (the client clamps, HubInlineTests).
    status, body = bot.post("inline-progress", title="Parcel", template="progress", fields={"title": "Parcel", "steps": ["Packed", "Shipped"], "current": 1e20, "percent": 1e20}, html=STAT_HTML, size="s", sizes=["s", "m"], link={"chat": True})
    dev.hub("pull")
    dev.hub("inline-open")
    line = wait(lambda: (inline_card(dev.state(), ids["inline-progress"]) or {}).get("card_value"), timeout=8)
    ok, st, err = dev.hub("state")
    refused = status == 400 and ("percent" in json.dumps(body) or "current" in json.dumps(body))
    check("11. a bot's percent 1e20 does not crash (refused by the plugin, or the card reads 100%)", ok and ((refused and line == "Shipped · 50%") or (status == 200 and line == "100%")), (status, (body.get("detail") or body.get("error")), err, line))

    # "N more" while open: the band lays out again at its new height, still open whole.
    bot.post("inline-list", title="Builds", template="list", fields={"title": "Builds", "rows": [{"label": "Staging", "value": "412"}]}, html=STAT_HTML, size="s", sizes=["s", "m"])
    wait(lambda: widget_of(dev.hub("pull")[1], "inline-list"), timeout=8)
    dev.hub("inline-close")
    dev.hub("capacity", value=2)
    time.sleep(0.5)
    dev.hub("inline-open")
    before = inline_of(dev.state())
    footer = before.get("footer") or {}
    if dev.axe and footer.get("center"):
        dev.tap_xy(footer["center"]["x"], footer["center"]["y"])
    else:
        dev.hub("expand")
    time.sleep(1.5)
    after = inline_of(dev.state())
    check("12. \"N more\" while open: the band grows and stays open whole", "more" in (footer.get("title") or "") and (after.get("full_height") or 0) > (before.get("full_height") or 0) and abs((after.get("reveal") or 0) - (after.get("full_height") or -1)) < 1.5 and len(after.get("tiles") or []) > len(before.get("tiles") or []), (footer.get("title"), before.get("full_height"), after.get("full_height"), after.get("reveal")))
    dev.shot("inline-more-expanded")
    dev.hub("capacity", value=12)
    dev.hub("inline-close")

    # Opening from a list scrolled a little.
    time.sleep(1.0)
    state = dev.state()
    width = (state.get("window") or {}).get("width") or 402
    top = (state.get("chat_list") or {}).get("top") or 200
    dev.swipe(width / 2, top + 400, width / 2, top + 250, duration=0.4)
    time.sleep(1.5)
    scrolled = inline_of(dev.state()).get("list_offset")
    dev.hub("inline-open")
    inline = inline_of(dev.state())
    check("13. opening from a slightly scrolled list reveals the band open", (scrolled or 0) > 4 and inline.get("phase") == "open", (scrolled, inline.get("phase"), inline.get("reveal"), inline.get("full_height")))

    # Edit while open: the band goes and no gap stays above the list.
    if dev.axe:
        dev.tap_text("Edit")
        time.sleep(1.5)
        inline = inline_of(dev.state())
        check("14. Edit while open: the band goes, no gap above the list", not inline.get("available") and (inline.get("list_offset") or 0) >= -1.0, (inline.get("available"), inline.get("list_offset")))
        dev.shot("inline-edit")
        dev.tap_text("Done")
        time.sleep(1.0)
    dev.hub("inline-close")

    # Dark.
    if a.dark_shots:
        subprocess.run(["xcrun", "simctl", "ui", dev.udid, "appearance", "dark"], capture_output=True)
        time.sleep(2.0)
        dev.hub("inline-open")
        dev.shot("inline-open-dark")
        dev.hub("inline-close")
        subprocess.run(["xcrun", "simctl", "ui", dev.udid, "appearance", "light"], capture_output=True)
        time.sleep(1.5)

    # The owner's demo shapes (wide m lists and progress, small progress/stat, a custom html one): compact cards in
    # the band, and in the panel (a folder tab other than All, from the launcher's Hub row; the Apps tab), never the
    # 96 pt pictures (TestFlight 32309).
    demo_cases(a, bot, dev)

    # Option B and the bot's visual (owner 2026-12-07): a long value takes the row, short ones stay 2-up; no avatar.
    wide_cases(a, bot, dev)

    # An empty Hub: the pull is stock.
    for slug in INLINE_SLUGS:
        bot.delete(slug)
    wait(lambda: not any(widget_of(dev.hub("pull")[1], s) for s in INLINE_SLUGS), timeout=12)
    time.sleep(1.0)
    state = inline_pull(dev)
    check("10. an empty Hub: a pull opens nothing", not inline_of(state).get("available") and (inline_of(state).get("reveal") or 0) <= 0.5 and not state.get("panel"), (inline_of(state).get("available"), inline_of(state).get("reveal")))
    inline_pull(dev, distance=200, up=True)


DEMO = [
    ("demo-storage", "Демо · Состав хранилища", "m", "list", {"title": "Состав хранилища", "rows": [{"label": "Фото", "value": "54%"}, {"label": "Видео", "value": "31%"}, {"label": "Другое", "value": "15%"}]}, "Фото · 54% +2"),
    ("demo-services", "Демо · Состояние сервисов", "m", "list", {"title": "Сервисы", "rows": [{"label": "API", "value": "В норме", "state": "ok"}, {"label": "Очередь", "value": "Задержка", "state": "warn"}, {"label": "Экспорт", "value": "Ошибка", "state": "bad"}, {"label": "Бэкап", "value": "В очереди"}]}, "API · В норме +3"),
    ("demo-build", "Демо · Этапы сборки", "m", "progress", {"title": "Сборка", "steps": ["Сборка", "Тесты", "Выкладка"], "current": 1, "percent": 33, "eta": "≈ 4 мин"}, "Тесты · 33%"),
    ("demo-load", "Демо · Загрузка", "s", "progress", {"title": "Загрузка", "percent": 64}, "64%"),
    ("demo-latency", "Демо · Задержка", "s", "stat", {"title": "Задержка", "value": 128, "unit": "мс", "delta": "−12 мс", "spark": [140, 135, 131, 128]}, "128 мс"),
]


def nav(dev, what, **kw):
    argv = [sys.executable, str(TOOLS / "relay-remote.py"), dev.udid, "nav", "do=" + what] + [f"{k}={v}" for k, v in kw.items()]
    out = subprocess.run(argv, capture_output=True, text=True, env=dict(os.environ, RELAY_REMOTE_TIMEOUT="30"))
    try:
        return json.loads(out.stdout).get("extra", {})
    except ValueError:
        return {}


def compact(cards, width):
    """All cards compact: 56 pt; two to a row (an odd last one across the row)."""
    if not cards:
        return False
    half = (width - 24 - 8) // 2
    ok = all(abs(c["frame"]["height"] - 56) < 1 for c in cards)
    for i, c in enumerate(cards):
        w = c["frame"]["width"]
        last_odd = i == len(cards) - 1 and len(cards) % 2 == 1
        ok = ok and (abs(w - (width - 24)) < 2 if last_odd else abs(w - half) < 2)
    return ok


def demo_cases(a, bot, dev):
    # The Hub to the demo widgets alone (at most 8 cards show before "N more").
    for slug in INLINE_SLUGS:
        bot.delete(slug)
    for slug, title, size, template, fields, _ in DEMO:
        bot.post(slug, title=title, template=template, fields=fields, html=STAT_HTML, size=size, sizes=["s", "m"])
    bot.post("demo-test", title="Тестовый виджет", html=COUNT_HTML, data={"n": 1, "label": "Тест"}, size="s", sizes=["s", "m"])
    wait(lambda: all(widget_of(dev.hub("pull")[1], s) for s in [d[0] for d in DEMO] + ["demo-test"]), timeout=20)
    ids = {d[0]: f"{bot.id}.{d[0]}" for d in DEMO}
    expected = {ids[d[0]]: d[5] for d in DEMO}
    width = (dev.state().get("window") or {}).get("width") or 402

    def lines_ok(cards):
        got = {c.get("id"): c.get("card_value") for c in cards}
        return all(got.get(k) == v for k, v in expected.items()) and got.get(f"{bot.id}.demo-test") == ""

    dev.hub("inline-open")
    cards = inline_of(dev.state()).get("tiles") or []
    check("15. demo widgets in the band: compact cards (wide ones too), the lines", compact(cards, width) and lines_ok(cards), [(c.get("card_title"), c.get("card_value"), c["frame"]["width"], c["frame"]["height"]) for c in cards])
    dev.shot("demo-band")
    dev.hub("inline-close")

    # The panel from the launcher's Hub row on a folder tab other than All.
    if dev.axe:
        folder_ok = dev.tap_text(a.folder)
        time.sleep(1.5)
        apps = next((t for t in nav(dev, "state").get("tabs", []) if t.get("name") == "apps"), {})
        frame = apps.get("frame")
        opened = False
        if folder_ok and frame:
            dev.hold_xy(frame[0] + frame[2] / 2, frame[1] + frame[3] / 2, seconds=0.9)
            opened = dev.tap_text("Hub")
        wait(lambda: (dev.state().get("panel") or {}).get("phase") == "open", timeout=5)
        state = dev.state()
        panel = state.get("panel") or {}
        cards = panel.get("tiles") or []
        check(f"16. the panel on the {a.folder} folder (launcher's Hub row): compact cards, not pictures", opened and panel.get("sheet") and compact(cards, width) and lines_ok(cards), (opened, panel.get("phase"), [(c.get("card_value"), c["frame"]["width"], c["frame"]["height"]) for c in cards]))
        dev.shot("demo-panel-folder")
        dev.hub("close")
        time.sleep(0.8)
        all_folder(dev, a.folder)
        time.sleep(1.0)

    # The panel on the Apps tab.
    dev.hub("tab", value="apps")
    time.sleep(1.0)
    dev.hub("open")
    state = dev.state()
    panel = state.get("panel") or {}
    cards = panel.get("tiles") or []
    column = (panel.get("column") or {}).get("width") or width
    check("17. the panel on the Apps tab: compact cards", panel.get("sheet") and compact(cards, column) and lines_ok(cards), (panel.get("phase"), column, [(c.get("card_value"), c["frame"]["width"], c["frame"]["height"]) for c in cards]))
    dev.shot("demo-panel-apps")
    dev.hub("close")
    dev.hub("tab", value="chats")
    for slug in [d[0] for d in DEMO] + ["demo-test"]:
        if not a.keep:
            bot.delete(slug)


def all_folder(dev, folder):
    """Selects the chat list's All folder: the pill left of `folder` (found by OCR)."""
    env = dict(os.environ, AXE=dev.axe or "")
    out = subprocess.run([sys.executable, str(TOOLS / "relay-axe.py"), dev.udid, "ocr"], capture_output=True, text=True, env=env).stdout
    for line in out.splitlines():
        if f'"{folder}"' in line and "@" in line:
            pos, size = line.rsplit("@", 1)[1].split()
            x, y = (int(v) for v in pos.split(","))
            h = int(size.split("x")[1])
            return dev.tap_xy(max(20, x - 80), y + h / 2)
    note(f"all_folder: no {folder!r} on screen")
    return False


WIDE = [
    # slug, title, template, fields, visual, the line, the span, the visual's kind
    ("wide-ring", "Загрузка", "progress", {"title": "Загрузка", "percent": 64, "tone": "info"}, {"chart": "ring"}, "64%", "half", "ring"),
    ("wide-plain", "Deploys", "stat", {"title": "Deploys", "value": "3", "unit": "green", "tone": "ok"}, None, "3 green", "half", ""),
    ("wide-long", "Посылка DHL 8083", "list", {"title": "Посылка DHL 8083", "rows": [{"label": "Посылка прибыла в пункт выдачи"}]}, {"icon": "📦"}, "Посылка прибыла в пункт выдачи", "full", "icon"),
    ("wide-spark", "Задержка API", "stat", {"title": "Задержка API", "value": 128, "unit": "мс", "spark": [140, 152, 135, 131, 128], "tone": "warn"}, {"chart": "spark"}, "128 мс", "half", "spark"),
    ("wide-mid", "МИД · 20:20", "stat", {"title": "МИД · 20:20", "value": "21.12", "caption": "· нет слотов"}, None, "21.12 · нет слотов", "half", ""),
    ("wide-bars", "Хранилище", "list", {"title": "Хранилище", "rows": [{"label": "Фото", "value": "54%"}, {"label": "Видео", "value": "31%"}, {"label": "Другое", "value": "15%"}]}, {"chart": "bars"}, "Фото · 54% +2", "half", "bars"),
]


def wide_cases(a, bot, dev):
    """Option B (a headline too long for half the row takes the row, one line; order kept) and the visual (an emoji
    or a chart from the fields; none: no slot); no avatar, the menu names the bot. Light and dark shots."""
    status, config = bot.config()
    if "hub_visual" not in (config.get("features") or []):
        check("18. the plugin has hub_visual (0.16.4)", False, config.get("features"))
        return
    for slug in INLINE_SLUGS + [d[0] for d in DEMO] + ["demo-test"]:
        bot.delete(slug)
    posted = []
    for slug, title, template, fields, visual, *_ in WIDE:
        extra = {"visual": visual} if visual else {}
        posted.append(bot.post(slug, title=title, template=template, fields=fields, html=STAT_HTML, size="s", sizes=["s", "m"], **extra))
    check("18. the bot's six cards with visuals are accepted", all(s == 200 for s, _ in posted), [(s, (b.get("detail") or b.get("error"))) for s, b in posted if s != 200])
    wait(lambda: all(widget_of(dev.hub("pull")[1], d[0]) for d in WIDE), timeout=20)
    dev.hub("tab", value="chats")
    if dev.axe:
        # The band is on the main list only (demo_cases may leave a folder selected). Neither OCR nor the AX tree
        # finds the short "All" pill: tap left of the folder tab OCR does find.
        all_folder(dev, a.folder)
        time.sleep(1.0)
    dev.hub("inline-open")
    dev.hub("inline-close")
    time.sleep(0.8)
    state = inline_pull(dev)
    cards = inline_of(state).get("tiles") or []
    ids = {f"{bot.id}.{d[0]}": d for d in WIDE}
    got = {c.get("id"): c for c in cards}
    width = (state.get("window") or {}).get("width") or 402
    rows = []
    for wid, d in ids.items():
        c = got.get(wid) or {}
        rows.append((d[0], c.get("card_value"), c.get("card_span"), c.get("card_visual"), round((c.get("frame") or {}).get("width") or 0)))
    lines_ok = all((got.get(w) or {}).get("card_value") == d[5] for w, d in ids.items())
    spans_ok = all((got.get(w) or {}).get("card_span") == d[6] for w, d in ids.items())
    visual_ok = all((got.get(w) or {}).get("card_visual") == d[7] for w, d in ids.items())
    check("18. the lines, spans (the long Russian value takes the row) and visuals", len(cards) == len(WIDE) and lines_ok and spans_ok and visual_ok, rows)
    if len(cards) != len(WIDE):
        dev.shot("wide-missing")
        return
    sys.path.insert(0, str(REPO / "infra" / "relay-browser" / "hub"))
    import card_vectors  # the shared rules (compact-lines.json's generator)
    spans = [c.get("card_span") for c in cards]
    want_frames, _ = card_vectors.frames(spans, width - 24)
    sizes = [(round(c["frame"]["width"]), round(c["frame"]["height"])) for c in cards]
    check("18. the cards' widths are the shared rule's (a full card or a lone half card the whole grid), all 56 pt", sizes == [(f[2], f[3]) for f in want_frames], (sizes, want_frames))
    want = [[cards[i].get("id") for i in row] for row in card_vectors.rows(spans)]
    got_rows = {}
    for c in cards:
        got_rows.setdefault(round(c["frame"]["y"]), []).append(c)
    rows_seen = [[c.get("id") for c in sorted(r, key=lambda c: c["frame"]["x"])] for _, r in sorted(got_rows.items())]
    check("18. the rows follow the shared rule (half cards in order, a full card after the open pair)", rows_seen == want, (rows_seen, want))
    lone = []
    by_row = {}
    for c in cards:
        by_row.setdefault(round(c["frame"]["y"]), []).append(c)
    for y, row in by_row.items():
        if len(row) == 1 and row[0]["frame"]["width"] < (width - 24) / 2:
            lone.append(row[0].get("id"))
    check("18. never a lone half card at the left", not lone, lone)
    dev.shot("wide-light")
    long_card = got.get(f"{bot.id}.wide-long") or {}
    bot_name = long_card.get("bot_name") or ""
    if dev.axe and long_card.get("center"):
        held = dev.hold_xy(long_card["center"]["x"], long_card["center"]["y"])
        seen = held and dev.axe_cmd("wait-text", f"from {bot_name}", "--timeout", 4)
        time.sleep(0.6)
        dev.shot("wide-menu")
        check("18. the card's menu names the bot (no avatar on the card)", seen, bot_name)
        dev.tap_xy(width / 2, 70)  # outside the menu: it closes
        time.sleep(1.0)
    ok, st, err = dev.hub("inline-menu", id=f"{bot.id}.wide-ring")
    menu = st.get("menu") or []
    check("18. the menu still offers its actions", any(m.startswith("Open Chat") for m in menu) and "Remove" in menu and any(m.startswith("Mute") for m in menu), menu)
    subprocess.run(["xcrun", "simctl", "ui", dev.udid, "appearance", "dark"], capture_output=True)
    time.sleep(2.0)
    dev.hub("inline-open")
    time.sleep(0.8)
    dev.shot("wide-dark")
    dev.hub("inline-close")
    # The panel (Apps tab) draws the same cards, dark.
    dev.hub("tab", value="apps")
    time.sleep(1.0)
    dev.hub("open")
    time.sleep(0.8)
    panel = dev.state().get("panel") or {}
    pcards = panel.get("tiles") or []
    pgot = {c.get("id"): c for c in pcards}
    check("18. the panel (Apps tab): the same spans and visuals", all((pgot.get(w) or {}).get("card_span") == d[6] and (pgot.get(w) or {}).get("card_visual") == d[7] for w, d in ids.items()), [(c.get("id"), c.get("card_span"), c.get("card_visual"), c["frame"]["width"]) for c in pcards])
    dev.shot("wide-panel-dark")
    dev.hub("close")
    subprocess.run(["xcrun", "simctl", "ui", dev.udid, "appearance", "light"], capture_output=True)
    time.sleep(1.5)
    dev.hub("tab", value="apps")
    time.sleep(0.5)
    dev.hub("open")
    time.sleep(0.8)
    dev.shot("wide-panel-light")
    dev.hub("close")
    dev.hub("tab", value="chats")
    if not a.keep:
        for d in WIDE:
            bot.delete(d[0])


def finish(a):
    passed = sum(1 for c in checks if c["ok"])
    (Path(a.shots) / "checks.json").write_text(json.dumps({"passed": passed, "total": len(checks), "checks": checks}, indent=2))
    print(f"{passed}/{len(checks)} passed; {Path(a.shots) / 'checks.json'}")
    sys.exit(0 if passed == len(checks) else 1)


# MARK: relevance on the Hub (relevance design §2.6, catalog scenario 25)

REPO = TOOLS.parent
RH = {"notes": "rh-notes", "weather": "rh-weather", "commute": "rh-commute", "meeting": "rh-meeting", "water": "rh-water", "extra": "rh-extra"}

PLAIN_HTML = """<!doctype html><style>body{margin:0;padding:12px 14px;font:600 14px -apple-system,system-ui;
color:var(--tg-theme-text-color)}small{display:block;color:var(--tg-theme-hint-color);font-weight:400;margin-top:4px}</style>
<div id=t></div><small id=s></small><script>const TW=window.TelegramWidget;function st(){try{return JSON.parse(TW&&TW.publicData)||{}}catch(e){return{}}}
function render(){const s=st();document.getElementById('t').textContent=s.title||'';document.getElementById('s').textContent=s.line||''}
if(TW){TW.onEvent('publicDataChanged',render)}render();TW&&TW.ready()</script>"""


def relevance(dev, what, **kw):
    """`relevance do=<what>` (the relevance agent's debug ops: set-now, state, explain)."""
    argv = [sys.executable, str(TOOLS / "relay-remote.py"), dev.udid, "relevance", "do=" + what] + [f"{k}={v}" for k, v in kw.items()]
    out = subprocess.run(argv, capture_output=True, text=True, env=dict(os.environ, RELAY_REMOTE_TIMEOUT="30"))
    try:
        result = json.loads(out.stdout)
    except ValueError:
        return False, {}, (out.stderr.strip() or out.stdout.strip())[:300]
    return bool(result.get("ok")), result.get("extra", {}) or {}, result.get("error")


def composed(dev):
    return (dev.hub("compose")[1].get("compose")) or {}


def has_hole(tiles):
    """A half row left empty: an s tile alone on its row, followed by a wider tile (back-fill, SPEC §4, fills it when
    there is a small tile to move)."""
    half = False
    for t in tiles or []:
        if t.get("size") == "s":
            half = not half
        elif half:
            return True
    return False


def slugs(items):
    return [t.get("slug") for t in items or []]


def set_aside(bot, dev):
    """The scenario wants the Hub to itself: the bot's own other widgets are kept (meta, data, html) and removed (at
    most 6 per bot), other bots are muted for the run. `restore` puts both back."""
    status, theirs = bot.hub()
    kept = []
    for w in (theirs.get("widgets") or []) if status == 200 else []:
        if w.get("slug") in RH.values():
            continue
        hs, html = 0, ""
        try:
            req = urllib.request.Request(bot.base.rstrip("/") + PLUGIN + f"/v1/hub/widgets/{bot.id}/{w['slug']}/html?user_id={bot.user}&channel_id={bot.channel}", headers={"Authorization": "Bearer " + bot.token})
            with urllib.request.urlopen(req, timeout=20) as r:
                hs, html = r.status, r.read().decode()
        except Exception as e:  # noqa: BLE001
            note(f"html of {w.get('slug')}: {e}")
        if hs != 200:
            note(f"{w.get('slug')}: no html, left in place")
            continue
        kept.append((w, html))
    # Kept on disk first: a run that dies still leaves what to put back.
    Path(dev.shots / "set-aside.json").write_text(json.dumps([{"meta": w, "html": html} for w, html in kept]))
    for w, _ in kept:
        bot.delete(w["slug"])
    others = sorted({w.get("bot") for w in ((dev.hub("pull")[1].get("store") or {}).get("widgets") or []) if w.get("bot") and w.get("bot") != bot.id})
    for other in others:
        dev.hub("mute", bot=other)
    note(f"set aside {len(kept)} of the bot's own widgets, muted {len(others)} other bots")
    return kept, others


def restore(bot, dev, kept, others):
    for w, html in kept:
        fields = {k: w[k] for k in ("title", "data", "size", "sizes", "link", "template", "fields", "stale_after", "expires_at", "relevance") if w.get(k) is not None}
        if fields.get("template"):
            # A template widget's data is its fields (the plugin refuses data beside a template).
            fields.pop("data", None)
        status, body = bot.post(w["slug"], html=html, **fields)
        if status != 200:
            note(f"restore {w['slug']}: {status} {body.get('error')} {body.get('detail')} (kept in set-aside.json)")
    for other in others:
        dev.hub("unmute", bot=other)


def relevance_hub_cases(a, bot, dev):
    kept, others = set_aside(bot, dev)
    try:
        relevance_hub_run(a, bot, dev)
    finally:
        restore(bot, dev, kept, others)


def relevance_hub_run(a, bot, dev):
    """Catalog scenario 25 (one weekday in the Hub, a phone's six half-row units) on the device, with the engine's
    clock moved by `relevance do=set-now`. The widgets the device can drive from Hub data and the clock are the
    catalog's own (rain-soon, commute, hub-meeting, water-cooldown, a pinned notes tile); the event-driven research
    task and pill stock (Hub widgets carry data, not an event log) are stood in for by one spec-less tile, so at 11:00
    that tile, not the water, waits behind "1 more". Times are the scenario's local times in the device's zone."""
    import datetime
    catalog = json.loads((REPO / "infra/relay-browser/relevance/catalog.json").read_text())
    specs = json.loads((REPO / "infra/relay-browser/relevance/vectors/scenarios.json").read_text())["specs"]
    day = datetime.datetime.fromtimestamp(catalog["hub_day"]["from"] / 1000, datetime.timezone(datetime.timedelta(hours=3))).date()
    local_zone = datetime.datetime.now().astimezone().tzinfo

    def L(hhmm):
        h, m = (int(x) for x in hhmm.split(":"))
        return int(datetime.datetime(day.year, day.month, day.day, h, m, tzinfo=local_zone).timestamp() * 1000)

    def set_now(hhmm):
        ok, _, err = relevance(dev, "set-now", value=L(hhmm))
        if not ok:
            note(f"set-now {hhmm}: {err}")
        time.sleep(1.0)

    ids = {k: f"{bot.id}.{v}" for k, v in RH.items()}
    ok, state, err = relevance(dev, "state")
    if not check("R1. the device runs the relevance engine (relevance do=state)", ok, err):
        return
    dev.hub("pull")
    check("R1. the device sees the hub feature", (dev.state().get("store") or {}).get("feature") == "on")
    dev.hub("smart", value="on")
    dev.hub("capacity", value=6)

    # R2. The bot places the day's widgets (each with its catalog spec and data).
    for slug in RH.values():
        bot.delete(slug)
        # Every choice of an earlier run goes (pins, snoozes, Show Less).
        relevance(dev, "forget", target=f"hub:{bot.id}.{slug}")
    meeting = {"next": {"start": L("11:00"), "end": L("11:45"), "title": "Design review"}}
    posts = [
        bot.post(RH["notes"], title="Notes", html=PLAIN_HTML, data={"title": "Notes", "line": "pinned by you"}, size="s", sizes=["s"]),
        bot.post(RH["weather"], title="Weather", html=PLAIN_HTML, data={"weather": {"rain_3h": 0.1}, "title": "Weather", "line": "rain 10%"}, size="s", sizes=["s", "m"], relevance=specs["rain-soon"]),
        bot.post(RH["commute"], title="Commute", html=PLAIN_HTML, data={"title": "Commute", "line": "22 min to work"}, size="m", sizes=["s", "m"], relevance=specs["commute"]),
        bot.post(RH["meeting"], title="Meeting", html=PLAIN_HTML, data=dict(meeting, title="Design review", line="11:00"), size="s", sizes=["s", "m"], relevance=specs["hub-meeting"]),
        bot.post(RH["water"], title="Water", html=PLAIN_HTML, data={"title": "Water", "line": "a glass"}, size="s", sizes=["s"], relevance=specs["water-cooldown"]),
        bot.post(RH["extra"], title="Extra", html=PLAIN_HTML, data={"title": "Extra", "line": "no spec"}, size="s", sizes=["s"]),
    ]
    check("R2. the bot's six Hub widgets (catalog specs) are accepted", all(s == 200 for s, _ in posts), [(s, b.get("error"), b.get("detail")) for s, b in posts if s != 200])
    listed = wait(lambda: all(widget_of(dev.hub("pull")[1], s) for s in RH.values()), timeout=20)
    check("R2. the device lists them", listed)

    # R3. Always Show on the notes tile (the real menu), at 06:55.
    set_now("06:55")
    dev.hub("tab", value="chats")
    dev.hub("open")
    wait(lambda: (dev.state().get("panel") or {}).get("phase") == "open", timeout=4)
    tile = tile_of(dev.state(), ids["notes"]) or {}
    used_menu = dev.menu(tile, "Always Show")
    if not used_menu:
        dev.hub("pin", id=ids["notes"])
    c = composed(dev)
    check("R3. Always Show pins the notes tile first" + ("" if used_menu else " (debug op)"), (c.get("tiles") or [{}])[0].get("slug") == RH["notes"] and c["tiles"][0].get("pinned"), slugs(c.get("tiles")))
    dev.shot("rh-0655")
    dev.hub("close")

    # R4. 06:55 / 07:00: the commute enters at medium.
    c = composed(dev)
    check("R4. 06:55: no commute yet", RH["commute"] not in slugs(c.get("tiles")) and RH["commute"] in slugs(c.get("hidden")), (slugs(c.get("tiles")), c.get("hidden")))
    set_now("07:00")
    c = composed(dev)
    commute = next((t for t in c.get("tiles") or [] if t.get("slug") == RH["commute"]), None)
    check("R4. 07:00: the commute enters at medium", commute is not None and commute.get("size") == "m", c.get("tiles"))

    # R5. 10:55: the meeting grows to medium and takes the top, after the pin; the hint carries its reason.
    set_now("10:55")
    c = composed(dev)
    tiles = c.get("tiles") or []
    # Back-fill (SPEC §4): a small tile may fill the half row after the small pin; the meeting is the first wide tile.
    wide = [t for t in tiles[1:] if t.get("size") == "m"]
    check("R5. 10:55: the meeting is the first wide tile after the pin, medium", bool(wide) and wide[0].get("slug") == RH["meeting"] and [t.get("slug") for t in tiles].index(RH["meeting"]) <= 2, [(t.get("slug"), t.get("size"), t.get("priority")) for t in tiles])
    check("R5. the hint's label is the meeting's reason (priority 93)", c.get("hint_label") == "Design review", c.get("hint_label"))
    label = wait(lambda: isinstance(dev.state().get("hint_label"), dict), timeout=6)
    check("R5. the label shows under the chat list's title", label and dev.state()["hint_label"].get("text") == "Design review", dev.state().get("hint_label"))
    dev.shot("rh-1055-hint")

    # R6. 11:00: rain (the bot's data update) makes the weather medium; one tile waits behind "1 more".
    set_now("11:00")
    status, body = bot.patch(RH["weather"], data={"weather": {"rain_3h": 0.7}, "title": "Weather", "line": "rain 70%"})
    check("R6. the bot's rain update is accepted", status == 200, (status, body))
    wait(lambda: '"rain_3h":0.7' in ((widget_of(dev.state(), RH["weather"]) or {}).get("data") or ""), timeout=10)
    c = wait(lambda: (lambda c: c if next((t for t in c.get("tiles") or [] if t.get("slug") == RH["weather"] and t.get("size") == "m"), None) else None)(composed(dev)), timeout=8) or composed(dev)
    check("R6. 11:00: the weather is medium", any(t.get("slug") == RH["weather"] and t.get("size") == "m" for t in c.get("tiles") or []), c.get("tiles"))
    check("R6. 11:00: no half-row hole (back-fill)", not has_hole(c.get("tiles")), [(t.get("slug"), t.get("size")) for t in c.get("tiles") or []])
    check("R6. the budget holds (at most 6 units) and one tile waits behind more", c.get("units", 99) <= 6 and slugs(c.get("more")) == [RH["extra"]], (c.get("units"), slugs(c.get("more"))))
    dev.hub("open")
    wait(lambda: (dev.state().get("panel") or {}).get("phase") == "open", timeout=4)
    panel = dev.state().get("panel") or {}
    check('R6. the panel says "1 more"', ((panel.get("more_row") or {}).get("title") or "") == "1 more", panel.get("more_row"))
    dev.shot("rh-1100-more")
    more = panel.get("more_row") or {}
    if dev.axe and more.get("center"):
        dev.tap_xy(more["center"]["x"], more["center"]["y"])
    else:
        dev.hub("expand")
    expanded = wait(lambda: tile_of(dev.state(), ids["extra"]), timeout=4)
    check("R6. a tap on it brings the tile in", expanded)
    dev.shot("rh-1100-expanded")

    # R7. Hide for Now ▸ 1 Hour on the water (the real menu); End Snooze from Hidden for Now brings it back.
    tile = tile_of(dev.state(), ids["water"]) or {}
    used_menu = dev.menu(tile, "Hide for Now", "1 Hour")
    if not used_menu:
        dev.hub("snooze", id=ids["water"], value="hour")
    hidden = wait(lambda: any(h.get("slug") == RH["water"] and h.get("by") == "snooze" for h in composed(dev).get("hidden") or []), timeout=6)
    check("R7. Hide for Now ▸ 1 Hour hides it with the person's reason" + ("" if used_menu else " (debug op)"), hidden, composed(dev).get("hidden"))
    panel = dev.state().get("panel") or {}
    check('R7. the panel offers "hidden for now"', "hidden for now" in ((panel.get("hidden_row") or {}).get("title") or ""), panel.get("hidden_row"))
    ok, _, err = dev.hub("hidden-action", id=ids["water"], value="end-snooze")
    back = wait(lambda: RH["water"] in slugs(composed(dev).get("tiles")) + slugs(composed(dev).get("more")), timeout=6)
    check("R7. End Snooze (Hidden for Now) brings it back", ok and back, err)

    # R8. Show Less Like This (the real menu) reaches the engine.
    tile = tile_of(dev.state(), ids["extra"]) or {}
    used_menu = dev.menu(tile, "Show Less Like This")
    if not used_menu:
        dev.hub("show-less", id=ids["extra"])
    _, rstate, _ = relevance(dev, "explain", target="hub:" + ids["extra"], surface="hub")
    explain = rstate.get("explain") or {}
    check("R8. Show Less Like This reaches the engine (one level)" + ("" if used_menu else " (debug op)"), (explain.get("person") or {}).get("less", 0) >= 1, (explain.get("person"), explain.get("verdict")))
    dev.hub("close")

    # R9. 21:00: three small tiles, a panel one and a half rows tall.
    status, _ = bot.patch(RH["weather"], data={"weather": {"rain_3h": 0.2}, "title": "Weather", "line": "rain 20%"})
    time.sleep(2.5)
    set_now("21:00")
    c = composed(dev)
    check("R9. 21:00: three small tiles, three units", len(c.get("tiles") or []) == 3 and all(t.get("size") == "s" for t in c["tiles"]) and c.get("units") == 3, [(t.get("slug"), t.get("size")) for t in c.get("tiles") or []])
    check("R9. the water is hidden for the night with its reason", any(h.get("slug") == RH["water"] and "09:00" in (h.get("reason") or "") for h in c.get("hidden") or []), c.get("hidden"))
    dev.hub("open")
    wait(lambda: (dev.state().get("panel") or {}).get("phase") == "open", timeout=4)
    dev.shot("rh-2100")
    dev.hub("close")

    # R10. Smart Hub off: every widget in the person's order, nothing hidden; on again.
    dev.hub("smart", value="off")
    c = composed(dev)
    check("R10. Smart Hub off: all six widgets, nothing hidden, no budget", len(c.get("tiles") or []) == 6 and not c.get("hidden") and not c.get("more") and c.get("smart") is False, (slugs(c.get("tiles")), c.get("hidden")))
    dev.hub("smart", value="on")
    check("R10. Smart Hub on again", composed(dev).get("smart") is True)

    # R11. A scene: the bot composes its morning.
    scenes_src = {"scenes": [{"id": "morning", "name": "Morning", "when": "daypart == 'morning' && !is_weekend", "priority": 72, "slots": [{"widget": RH["weather"], "size": "m"}, {"widget": RH["commute"], "size": "m"}]}]}
    compiled = None
    try:
        sys.path.insert(0, str(REPO / "tools/hermes-relay-browser"))
        from relay_browser.relex.checker import compile_scenes  # noqa: E402
        result = compile_scenes(scenes_src)
        compiled = result.get("compiled")
    except Exception as e:  # noqa: BLE001
        note(f"compile_scenes: {e}")
    if compiled:
        status, body = http(bot.base, bot.token, "PUT", PLUGIN + "/v1/hub/scenes", {"user_id": bot.user, "channel_id": bot.channel, "scenes": compiled})
        check("R11. the bot's scenes are accepted", status == 200, (status, body))
        set_now("07:30")
        scene = wait(lambda: ((dev.hub("scene-state")[1].get("scenes") or {}).get(bot.id) or {}).get("id") == "morning", timeout=12)
        check("R11. 07:30: the morning scene is active", scene, dev.hub("scene-state")[1].get("scenes"))
        c = composed(dev)
        tiles = slugs(c.get("tiles"))
        check("R11. the scene's slots in its order, the pin untouched", tiles[:1] == [RH["notes"]] and RH["weather"] in tiles and RH["commute"] in tiles and tiles.index(RH["weather"]) < tiles.index(RH["commute"]), tiles)
        check("R11. the bot's other widgets: Not part of Morning", any((h.get("reason") or "") == "Not part of Morning" for h in c.get("hidden") or []), c.get("hidden"))
        http(bot.base, bot.token, "PUT", PLUGIN + "/v1/hub/scenes", {"user_id": bot.user, "channel_id": bot.channel, "scenes": None})
    else:
        check("R11. the scenes compile (tools/hermes-relay-browser)", False, "compile_scenes unavailable")

    relevance(dev, "set-now", reset=1)
    for slug in RH.values():
        relevance(dev, "forget", target=f"hub:{bot.id}.{slug}")
    if not a.keep:
        for slug in RH.values():
            bot.delete(slug)


if __name__ == "__main__":
    main()
