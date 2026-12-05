#!/usr/bin/env python3
"""Relevance P5 end to end (SPEC.md §8): relevance_explain (device), relevance_snapshot (apps, hub; at, with, theme) and
widget_snapshot face through the Hermes tool code, as the bot, against a simulator signed in as the person. Saves each
answer's JSON and PNG, and checks that nothing real changes (the device's log and state, the server's events, the
person's choices, the tab, the device's report).

  RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> RELAY_BROWSER_USER_ID=<person> \
  RELAY_BROWSER_CHANNEL_ID=<bot DM> RELAY_P5_UDID=<sim> [RELAY_P5_OUT=dir] [RELAY_P5_DEVICE_NAME=<device name>] \
  tools/relay_relevance_p5_smoke.py
"""
import base64, hashlib, importlib.util, json, os, subprocess, sys, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UDID = os.environ.get("RELAY_P5_UDID") or sys.exit("RELAY_P5_UDID (the simulator) is required")
OUT = Path(os.environ.get("RELAY_P5_OUT") or ROOT / "artifacts" / "relevance-p5")
OUT.mkdir(parents=True, exist_ok=True)
os.environ.setdefault("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065")
for name in ("RELAY_BROWSER_MM_TOKEN", "RELAY_BROWSER_USER_ID", "RELAY_BROWSER_CHANNEL_ID"):
    if not os.environ.get(name):
        sys.exit(name + " is required")
DEVICE_NAME = os.environ.get("RELAY_P5_DEVICE_NAME", "Relay Agent Browser iPhone")
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "tools/hermes-relay-browser"))
spec = importlib.util.spec_from_file_location("smoke", ROOT / "tools/relay_relevance_smoke.py")
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)
from relay_browser.relevance import relay_relevance  # noqa: E402
from relay_browser.snapshots import relay_widget_snapshot  # noqa: E402

base, token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
USER, CHANNEL = os.environ["RELAY_BROWSER_USER_ID"], os.environ["RELAY_BROWSER_CHANNEL_ID"]
checks = []


def check(name, ok, detail=""):
    checks.append({"name": name, "ok": bool(ok), "detail": str(detail)[:500]})
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else "  " + str(detail)[:400]), flush=True)


def api(method, path, body=None, raw_body=None):
    return smoke.http(base, token, method, smoke.PLUGIN + path, body, timeout=60, raw_body=raw_body)


def remote(what, **kw):
    return smoke.remote(UDID, "relevance", do=what, **kw)


def screen(name):
    path = OUT / f"screen-{name}.png"
    subprocess.run(["xcrun", "simctl", "io", UDID, "screenshot", str(path)], capture_output=True)
    return path


def save(name, out):
    """A tool answer: str (JSON) or a multimodal dict. → (json dict, png path?)"""
    png = None
    if isinstance(out, dict) and out.get("_multimodal"):
        data = json.loads(out["text_summary"])
        for part in out["content"]:
            if part.get("type") == "image_url":
                url = part["image_url"]["url"]
                png = OUT / f"{name}.png"
                png.write_bytes(base64.b64decode(url.split(",", 1)[1]))
    else:
        data = json.loads(out)
    (OUT / f"{name}.json").write_text(json.dumps(data, indent=1, ensure_ascii=False))
    print(f"  {name}: ok={data.get('ok')} {data.get('error') or ''} {(data.get('detail') or data.get('outcome') or '')[:200]}" + (f" png={png}" if png else ""), flush=True)
    return data, png


def real_state():
    ok, extra, err = remote("state")
    r = extra.get("relevance") or {}
    return {"stores": r.get("stores"), "person": r.get("person"), "clock": r.get("clockOverride"), "tab": (extra.get("tab") or {})}


# Setup: the smoke-coffee app with the catalog's coffee spec (a real push, before the baseline).
catalog = json.loads((ROOT / "infra/relay-browser/relevance/catalog.json").read_text())
coffee = next(s for s in catalog["scenarios"] if s["id"] == "coffee-restock")
status, listed = api("GET", "/v1/apps?user_id=" + USER)
existing = [x for x in (listed.get("apps", []) if status == 200 else []) if x.get("slug") == "smoke-coffee"]
if existing:
    app = existing[0]
else:
    status, app = api("POST", "/v1/apps", {"user_id": USER, "channel_id": CHANNEL, "slug": "smoke-coffee", "name": "Smoke Coffee", "icon": "☕", "color": "#8b5a2b"})
APP = app.get("id", "smoke-coffee")
print("app", APP, flush=True)
for change in coffee["run"].get("data", []):
    api("DELETE", f"/v1/apps/{APP}/data/{change['key']}")
files, info, refusal = smoke.coffee_files(coffee["spec"])
status, pushed = api("POST", f"/v1/apps/{APP}/versions", {"files": files, "message": "coffee with relevance (P5 e2e)"})
check("setup: push with relevance lock", status == 200, f"{status} {pushed}")
for i, e in enumerate(coffee["base"].get("events", [])):
    api("POST", f"/v1/apps/{APP}/events", {"events": [dict(e, id=f"smoke-base-{i}")]})
smoke.remote(UDID, "apps", do="pull")
remote("set-now", reset="1")
remote("sync")
time.sleep(3)
TARGET = f"widget:{APP}/buy"
exp = {e.get("rule") + ("@hub" if e.get("surface") == "hub" else ""): e["at"] for e in coffee["expect"]}
ev = coffee["run"]["events"]
data = coffee["run"]["data"]

before = real_state()
(OUT / "real-before.json").write_text(json.dumps(before, indent=1))
st, server_events_before = api("GET", f"/v1/apps/{APP}/events?after=0")
st2, rel_before = api("GET", f"/v1/relevance?user_id={USER}")
screen_before = screen("before")
check("setup: the device has the app's store", APP in (before["stores"] or {}), list((before["stores"] or {}).keys()))

# 1. explain on the device, now (no events since a month ago: empty).
d, _ = save("01-explain-now", relay_relevance({"action": "explain", "device": True, "target": TARGET}))
check("explain(device): answered by the device", d.get("ok") and (d.get("device") or {}).get("platform") == "ios", {k: d.get(k) for k in ("ok", "error", "detail", "computed", "device")})
check("explain(device): flat §8 shape", all(k in d for k in ("target", "at", "surface", "engine", "spec", "verdict", "lets", "rules", "person", "inputs")), sorted(d.keys()))
rules = d.get("rules") or []
check("explain(device): trace ends at the matched rule", bool(rules) and rules[-1].get("matched") is True and rules[-1].get("rule") == (d.get("verdict") or {}).get("rule"), rules)
check("explain(device): inputs tz IANA + last_events", (d.get("inputs") or {}).get("tz", "").count("/") >= 1 and isinstance((d.get("inputs") or {}).get("last_events"), list), d.get("inputs"))

# 2. explain at the catalog's "ordering" time with the started event as `with`.
w = {"events": [{"app": APP, "type": ev[0]["type"], "at": ev[0]["t"]}]}
d, _ = save("02-explain-with-started", relay_relevance({"action": "explain", "device": True, "target": TARGET, "at": exp["ordering"], "with": w}))
check("explain(with started, at ordering): ordering 80", (d.get("verdict") or {}).get("rule") == "ordering" and (d.get("verdict") or {}).get("priority") == 80, d.get("verdict") or d)
check("explain(with): composition promoted", (d.get("composition") or {}).get("section") in ("promoted", "pinned"), d.get("composition"))

# 3. explain: the hub surface at the ordered time with done + data.
w3 = {"events": [{"app": APP, "type": e["type"], "props": e.get("props"), "at": e["t"]} for e in ev],
      "data": [{"app": APP, "key": x["key"], "value": x["value"], "at": x["t"]} for x in data]}
d, _ = save("03-explain-hub-in-transit", relay_relevance({"action": "explain", "device": True, "target": TARGET, "surface": "hub", "at": exp["in_transit@hub"] if "in_transit@hub" in exp else exp["in_transit"], "with": w3}))
check("explain(hub, with done+data): in_transit", (d.get("verdict") or {}).get("rule") == "in_transit", d.get("verdict") or d)

# 4. snapshot apps now and as at "empty" (promoted), and with the run → ordered (hidden).
d, png = save("04-snapshot-apps-now", relay_relevance({"action": "snapshot", "surface": "apps"}))
tiles = d.get("tiles") or []
check("snapshot apps: device picture", d.get("ok") and png is not None and d.get("rendered_on") in ("phone", "tablet"), {k: d.get(k) for k in ("ok", "error", "detail", "computed", "fallback_reason")})
check("snapshot apps: others are anonymous", all((t.get("target") is None) == (not t.get("mine")) for t in tiles) and any(not t.get("mine") for t in tiles), tiles[:6])
mine = [t for t in tiles if t.get("mine")]
size = d.get("image_size") or [0, 0]
check("snapshot apps: grid picture readable (>= 700 px wide)", size[0] >= 700, size)
check("snapshot apps: own tile listed", any(t.get("target") == TARGET for t in mine), mine)
d, png = save("05-snapshot-apps-empty", relay_relevance({"action": "snapshot", "surface": "apps", "at": exp["empty"]}))
own = next((t for t in d.get("tiles") or [] if t.get("target") == TARGET), {})
check("snapshot apps at empty: promoted, 90", own.get("promoted") is True and own.get("priority") == 90, own)
d, png = save("06-snapshot-apps-ordered-with", relay_relevance({"action": "snapshot", "surface": "apps", "at": exp["ordered"], "with": w3}))
hid = [h for h in d.get("hidden") or [] if h.get("target") == TARGET]
check("snapshot apps at ordered with run: hidden with reason", bool(hid) and (hid[0].get("reason") or "").startswith("Ordered"), d.get("hidden"))
st_me, me = smoke.http(base, token, "GET", "/api/v4/users/me")
BOT = me.get("id")
own_apps = {x["id"] for x in listed.get("apps", []) if (x.get("bot_user_id") or BOT) == BOT} | {APP}
def owned(k):
    if k.startswith("hub:"):
        return k.startswith(f"hub:{BOT}.")
    return k.split(":", 1)[1].split("/", 1)[0] in own_apps
check("snapshot verdicts: own only", all(owned(k) for k in (d.get("verdicts") or {})), [k for k in (d.get("verdicts") or {}) if not owned(k)])
d, png = save("07-snapshot-apps-confirm-dark", relay_relevance({"action": "snapshot", "surface": "apps", "at": exp["confirm"], "theme": "dark",
                                                                 "with": {"events": [{"app": APP, "type": e["type"], "at": e["t"]} for e in ev[:2]]}}))
own = next((t for t in d.get("tiles") or [] if t.get("target") == TARGET), {})
check("snapshot apps at confirm (dark): m, 95", own.get("size") == "m" and own.get("priority") == 95 and d.get("theme") == "dark", own)

# 5. Hub snapshots.
d, png = save("08-snapshot-hub-now", relay_relevance({"action": "snapshot", "surface": "hub"}))
check("snapshot hub: device picture with units", d.get("ok") and png is not None and isinstance(d.get("units"), dict), {k: d.get(k) for k in ("ok", "error", "detail", "units", "fallback_reason")})
check("snapshot hub: own tiles only named", all((t.get("target") is None) == (not t.get("mine")) for t in d.get("tiles") or []), d.get("tiles"))
d, png = save("09-snapshot-hub-in-transit", relay_relevance({"action": "snapshot", "surface": "hub", "at": exp["ordered"], "with": w3}))
check("snapshot hub (with run): ok", d.get("ok") and png is not None, {k: d.get(k) for k in ("ok", "error", "detail")})

# 6. widget_snapshot face.
for face in ("ordering", "confirm", "empty"):
    d, png = save(f"10-face-{face}", relay_widget_snapshot({"app": APP, "widget": "buy", "face": face, "theme": "light"}))
    reports = d.get("widgets") or []
    check(f"widget_snapshot face={face}: rendered, face echoed", d.get("ok") and png is not None and reports and reports[0].get("face") == face, {k: d.get(k) for k in ("ok", "error", "detail", "outcome", "face_note")})
d, _ = save("11-face-unknown", relay_widget_snapshot({"app": APP, "widget": "buy", "face": "no-such-face"}))
check("widget_snapshot unknown face: bad_args", d.get("ok") is False and d.get("error") == "bad_args", d)

# After: nothing real changed.
time.sleep(2)
after = real_state()
(OUT / "real-after.json").write_text(json.dumps(after, indent=1))
st, server_events_after = api("GET", f"/v1/apps/{APP}/events?after=0")
st2, rel_after = api("GET", f"/v1/relevance?user_id={USER}")
screen_after = screen("after")
check("no real events on the device", (before["stores"] or {}).get(APP) == (after["stores"] or {}).get(APP), [(before["stores"] or {}).get(APP), (after["stores"] or {}).get(APP)])
check("no real events on the server", len(server_events_before.get("events") or []) == len(server_events_after.get("events") or []), [len(server_events_before.get("events") or []), len(server_events_after.get("events") or [])])
check("person unchanged, no clock override left", before["person"] == after["person"] and after["clock"] is None, [before["person"], after["person"], after["clock"]])
check("the tab unchanged", before["tab"].get("tiles") == after["tab"].get("tiles") and before["tab"].get("hidden") == after["tab"].get("hidden"), [before["tab"].get("tiles"), after["tab"].get("tiles")])
def this_device(rel):
    for x in (rel or {}).get("devices") or []:
        if x.get("name") == DEVICE_NAME:
            return {k: v for k, v in x.items() if k != "reported_at"}
    return None
check("device report unchanged (but reported_at)", this_device(rel_before) is not None and json.dumps(this_device(rel_before), sort_keys=True) == json.dumps(this_device(rel_after), sort_keys=True), "differs (see JSON)")
(OUT / "server-relevance-before.json").write_text(json.dumps(rel_before, indent=1))
(OUT / "server-relevance-after.json").write_text(json.dumps(rel_after, indent=1))
same = hashlib.sha256(screen_before.read_bytes()).hexdigest() == hashlib.sha256(screen_after.read_bytes()).hexdigest()
print("screen identical bytes:", same)
(OUT / "checks.json").write_text(json.dumps(checks, indent=1))
print("%d/%d passed" % (sum(c["ok"] for c in checks), len(checks)))
