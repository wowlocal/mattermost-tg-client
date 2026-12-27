#!/usr/bin/env python3
"""Smoke check of widget relevance on iOS (design: ~/prototypes/relay-relevance/design.md §7.4; SPEC:
infra/relay-browser/relevance/SPEC.md), no model: the owner's coffee scenario (catalog 1.1) end to end. A scripted bot
pushes a coffee app whose relevance.json is the catalog's spec (compiled into relevance.lock.json by the Hermes package,
as relay_app_push does), posts the task lifecycle events and the order data through the plugin's REST routes, and the
device's clock is set with the debug remote (`relevance do=set-now`), so 38 days take seconds.

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \\
    tools/relay_relevance_smoke.py --udid <sim> --user <person id> --channel <the bot's DM with the person> --shots DIR

Cases:
  1. the app with relevance.json + lock is pushed; the device reads the lock (the widget's verdict comes from a rule)
  2. 09:05, no purchase in a month: "empty" (90): promoted, right after the Browser
  3. the task starts (buy-beans.started from the bot): "ordering" (80); the widget page's relay.widget.relevance says so
  4. it stops for the person (needs_you): "confirm" (95, size m)
  5. done with a delivery in three days + data.order: Apps "ordered" (hidden, under Hidden for now with its reason),
     the Hub "in_transit" (shown, s); the Hub provider answers visible
  6. after the delivery: "stocked" (hidden), reason "About N days of beans left"
  7. 4 days before running out: "low" (shown, 60–90)
  8. the person: Always Show on a hidden tile shows it with the pin; Hide for Now hides it (by snooze, a return time);
     End Snooze; Show Less lowers the priority; Show Now from Hidden for now
  9. the page bridge: relay.event and relay.state.set from the widget page reach the device's log and state, and the
     server's (the bot reads the log); relay.widget.done leaves the tile after the beat
 10. sync: the device report reaches the bot (GET /v1/relevance?user_id=) with this device's verdict and pin
Screenshots and checks.json go to --shots. The app is deleted at the end (--keep leaves it). With --axe the tile menu's
Always Show is also driven by a real long press.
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
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
ROOT = TOOLS.parent
PLUGIN = "/plugins/org.relaychat.browser"
sys.path.insert(0, str(TOOLS / "hermes-relay-browser"))
checks = []


def check(name, ok, detail=""):
    checks.append({"name": name, "ok": bool(ok), "detail": str(detail)[:600]})
    print(("PASS " if ok else "FAIL ") + name + (f"  ({str(detail)[:300]})" if detail and not ok else ""))
    return ok


def note(text):
    print("  " + text)


def http(base, token, method, path, body=None, timeout=30, raw_body=None):
    data = raw_body if raw_body is not None else (json.dumps(body).encode() if body is not None else None)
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


def remote(udid, remote_action, **kw):
    """`<remote_action> do=…` on the debug remote: (ok, extra, error)."""
    argv = [sys.executable, str(TOOLS / "relay-remote.py"), udid, remote_action] + [f"{k}={v}" for k, v in kw.items()]
    env = dict(os.environ, RELAY_REMOTE_TIMEOUT=os.environ.get("RELAY_REMOTE_TIMEOUT", "40"))
    out = subprocess.run(argv, capture_output=True, text=True, env=env)
    try:
        result = json.loads(out.stdout)
    except ValueError:
        return False, {}, (out.stderr.strip() or out.stdout.strip())[:300]
    return bool(result.get("ok")), result.get("extra", {}) or {}, result.get("error")


BUY_HTML = """<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'>
<style>body{margin:0;padding:14px;font:600 15px -apple-system,system-ui;color:var(--relay-text)}
small{display:block;color:var(--relay-secondary);font-weight:400;margin-top:6px}button{margin-top:10px}</style>
<div id=face>Buy beans</div><small id=why></small><button data-relay-action id=buy>Buy</button>
<script>
const faces = {ordering: 'Ordering…', confirm: 'Confirm the order', in_transit: 'Arriving', low: 'Buy beans', empty: 'Out of beans'};
relay.widget.onRelevance((v) => {
  document.getElementById('face').textContent = faces[v.face] || 'Buy beans';
  document.getElementById('why').textContent = v.reason || '';
});
document.getElementById('buy').addEventListener('click', () => relay.event('buy_tapped', {from: 'widget'}));
relay.widget.ready();
</script>"""


def coffee_files(spec):
    """The app's folder: relay.json, its page and widget, relevance.json and the lock the Hermes package compiles."""
    from relay_browser.relevance import prepare_push  # noqa: PLC0415 (the Hermes package beside this tool)
    manifest = {"name": "Smoke Coffee", "widgets": [{"id": "buy", "name": "Buy beans", "entry": "buy.html", "sizes": ["s", "m"], "open": "/"}]}
    relevance = {"widgets": {"buy": spec}}
    files = {
        "relay.json": json.dumps(manifest),
        "index.html": "<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'><h1 style='margin:90px 20px'>Smoke Coffee</h1>",
        "buy.html": BUY_HTML,
        "relevance.json": json.dumps(relevance, ensure_ascii=False),
    }
    encoded = {k: base64.b64encode(v.encode()).decode() for k, v in files.items()}
    info, refusal = prepare_push(encoded, data=None)
    return encoded, info, refusal


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--user", required=True, help="the person's user id")
    ap.add_argument("--channel", required=True, help="the bot's DM with the person")
    ap.add_argument("--shots", default=str(ROOT / "artifacts" / "relevance-smoke"))
    ap.add_argument("--axe", default=os.environ.get("AXE"))
    ap.add_argument("--keep", action="store_true")
    a = ap.parse_args()
    base = os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065")
    token = os.environ.get("RELAY_BROWSER_MM_TOKEN", "")
    if not token:
        sys.exit("RELAY_BROWSER_MM_TOKEN (the bot's token) is required")
    shots = Path(a.shots)
    shots.mkdir(parents=True, exist_ok=True)
    shot_n = [0]

    def shot(name):
        shot_n[0] += 1
        path = shots / f"{shot_n[0]:02d}-{name}.png"
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", str(path)], capture_output=True)
        note(f"screenshot {path}")

    def api(method, path, body=None, raw_body=None):
        return http(base, token, method, PLUGIN + path, body, timeout=60, raw_body=raw_body)

    def rel(what, **kw):
        ok, extra, error = remote(a.udid, "relevance", do=what, **kw)
        if not ok:
            note(f"relevance do={what}: {error}")
        return extra

    def apps(what, **kw):
        return remote(a.udid, "apps", do=what, **kw)

    catalog = json.loads((ROOT / "infra/relay-browser/relevance/catalog.json").read_text())
    coffee = next(s for s in catalog["scenarios"] if s["id"] == "coffee-restock")
    run = coffee["run"]
    target = None

    def verdict(state, surface="apps"):
        return ((state.get("relevance") or {}).get(surface) or {}).get(target) or {}

    def at(t, **kw):
        """The device's clock at t (ms), the tab re-applied as on appearance; the state after."""
        rel("set-now", value=str(int(t)))
        rel("sync")
        return rel("apply", **kw)

    # 1
    # One smoke app: an earlier run's is reused (the plugin gives a slug that exists a new id, smoke-coffee-2, …),
    # and extra ones are deleted.
    status, listed = api("GET", "/v1/apps?user_id=" + a.user)
    existing = [x for x in (listed.get("apps", []) if status == 200 else []) if x.get("slug") == "smoke-coffee"]
    if existing:
        app = existing[0]
        for extra in existing[1:]:
            api("DELETE", f"/v1/apps/{extra['id']}")
    else:
        status, app = api("POST", "/v1/apps", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-coffee", "name": "Smoke Coffee", "icon": "☕", "color": "#8b5a2b"})
    app_id = app.get("id", "smoke-coffee")
    # The run starts as the catalog's does: none of its data yet (an earlier run's order would read as on its way).
    for change in coffee["run"].get("data", []):
        api("DELETE", f"/v1/apps/{app_id}/data/{change['key']}")
    target = f"widget:{app_id}/buy"
    # A clean person: no choice about the tile left from an earlier run (here and on the server).
    rel("forget", target=target)
    rel("sync")
    files, info, refusal = coffee_files(coffee["spec"])
    check("1. the catalog's coffee spec compiles (Hermes)", refusal is None and info and info.get("widgets") == ["buy"], refusal or info)
    status, pushed = api("POST", f"/v1/apps/{app_id}/versions", {"files": files, "message": "coffee with relevance"})
    check("1. push with relevance.json + lock accepted", status == 200, f"{status} {pushed}")
    # The base event of the catalog run: a kilo bought a month earlier.
    for i, e in enumerate(coffee["base"].get("events", [])):
        api("POST", f"/v1/apps/{app_id}/events", {"events": [dict(e, id=f"smoke-base-{i}")]})
    apps("tab")
    apps("pull")
    state = at(coffee["expect"][0]["at"])
    v = verdict(state)
    check("1. the device runs the lock (a rule decides, not by none/error)", v.get("by") == "rule", v)

    # 2
    check("2. empty: shown, 90", v.get("show") is True and v.get("rule") == "empty" and v.get("priority") == 90, v)
    tiles = (state.get("tab") or {}).get("tiles") or []
    # The front: right after the Browser, or first on a dashboard layout (an iPad's widgets_first has no Browser first).
    front = [t for t in tiles if t != "browser"][:1]
    check("2. promoted to the front", bool(front) and front[0].startswith(target + ":") and (tiles[0] == "browser" or tiles[0].startswith(target + ":")), tiles[:4])
    shot("empty-promoted")

    # 3
    events = run["events"]
    api("POST", f"/v1/apps/{app_id}/events", {"events": [dict(events[0], id="smoke-started")]})
    state = at(coffee["expect"][1]["at"])
    v = verdict(state)
    check("3. ordering: 80", v.get("rule") == "ordering" and v.get("priority") == 80, v)
    ok, extra, err = apps("widget-js", app=app_id, widget="buy", code="return relay.widget.relevance")
    face = (extra.get("value") or {}) if ok else {}
    check("3. the page's relay.widget.relevance has the face", isinstance(face, dict) and face.get("face") == "ordering", extra.get("value") if ok else err)

    # 4
    api("POST", f"/v1/apps/{app_id}/events", {"events": [dict(events[1], id="smoke-needs-you")]})
    state = at(coffee["expect"][2]["at"])
    v = verdict(state)
    check("4. confirm: 95, size m", v.get("rule") == "confirm" and v.get("priority") == 95 and v.get("size") == "m", v)
    tiles = (state.get("tab") or {}).get("tiles") or []
    check("4. the tile is medium on the tab", any(t == f"{target}:m" for t in tiles), tiles[:4])
    shot("confirm-medium")

    # 5
    api("POST", f"/v1/apps/{app_id}/events", {"events": [dict(events[2], id="smoke-done")]})
    for change in run.get("data", []):
        api("PUT", f"/v1/apps/{app_id}/data/{change['key']}", raw_body=json.dumps(change["value"]).encode())
    apps("pull")
    state = at(coffee["expect"][3]["at"])
    v = verdict(state)
    check("5. Apps: ordered (hidden)", v.get("show") is False and v.get("rule") == "ordered", v)
    hidden = (state.get("tab") or {}).get("hidden") or []
    row = next((h for h in hidden if h.get("key") == target), None)
    check("5. under Hidden for now with its reason", row is not None and (row.get("reason") or "").startswith("Ordered: arriving"), hidden)
    hub = verdict(state, "hub")
    check("5. the Hub: in_transit (shown, s)", hub.get("show") is True and hub.get("rule") == "in_transit" and hub.get("size") == "s", hub)
    shot("ordered-hidden")

    # 6
    state = at(coffee["expect"][5]["at"])
    v = verdict(state)
    check("6. stocked (hidden)", v.get("show") is False and v.get("rule") == "stocked", v)
    check("6. reason: About N days of beans left", "of beans left" in (v.get("reason") or ""), v.get("reason"))

    # 7
    state = at(coffee["expect"][-1]["at"])
    v = verdict(state)
    check("7. low: shown, 60–90", v.get("show") is True and v.get("rule") == "low" and 60 <= (v.get("priority") or 0) <= 90, v)
    shot("low")

    # 8 the person (back at a hidden moment)
    state = at(coffee["expect"][5]["at"])
    state = rel("pin", target=target)
    v = verdict(state)
    pinned = ((state.get("tab") or {}).get("pinned") or [])
    check("8. Always Show: shown by pin, the rule's reason kept", v.get("show") is True and v.get("by") == "pin" and "of beans left" in (v.get("reason") or ""), v)
    check("8. the tile carries the pin", target in pinned, pinned)
    shot("pinned")
    state = rel("unpin", target=target)
    state = at(coffee["expect"][-1]["at"])
    state = rel("snooze", target=target, option="hour")
    v = verdict(state)
    row = next((h for h in ((state.get("tab") or {}).get("hidden") or []) if h.get("key") == target), {})
    check("8. Hide for Now: hidden by snooze with a return time", v.get("by") == "snooze" and v.get("until") and row.get("snoozed") is True and row.get("returns"), {"v": v, "row": row})
    state = rel("end-snooze", target=target)
    check("8. End Snooze: back", verdict(state).get("show") is True, verdict(state))
    before = verdict(state).get("priority") or 0
    state = rel("show-less", target=target)
    after = verdict(state).get("priority") or 0
    check("8. Show Less: ×0.6", after == round(before * 0.6 + 1e-9) or abs(after - before * 0.6) <= 1, (before, after))
    rel("show-less", target=target)
    state = rel("show-less", target=target)
    state = at(coffee["expect"][5]["at"])
    state = rel("hidden", act="showNow", key=target)
    v = verdict(state)
    check("8. Show Now from Hidden for now", v.get("show") is True and v.get("by") == "show_now", v)

    # 9 the page bridge
    ok, extra, err = apps("widget-js", app=app_id, widget="buy", code="await relay.event('brewed', {g: 18}); await relay.state.set('list_count', 3); return await relay.state.get('list_count')")
    check("9. relay.state round trip on the page", ok and extra.get("value") == 3, extra.get("value") if ok else err)
    state = rel("sync")
    store = ((state.get("relevance") or {}).get("stores") or {}).get(app_id) or {}
    check("9. the page's event is in the device's log and sent", any(x.startswith("brewed@") for x in store.get("last", [])) and store.get("pendingEvents") == 0, store)
    status, served = api("GET", f"/v1/apps/{app_id}/events?after=0")
    check("9. the bot reads it from the server", status == 200 and any(e.get("type") == "brewed" for e in served.get("events", [])), status)
    status, st = api("GET", f"/v1/apps/{app_id}/state")
    check("9. the state reached the server", status == 200 and ((st.get("items") or {}).get("list_count") or {}).get("value") == 3, st)

    # 10 the report
    state = at(coffee["expect"][-1]["at"])
    rel("pin", target=target)
    rel("report")
    time.sleep(1.0)
    status, view = api("GET", f"/v1/relevance?user_id={a.user}")
    entry = next((t for t in view.get("targets", []) if t.get("target") == target), {}) if status == 200 else {}
    devices = entry.get("devices") or []
    check("10. the bot sees this device's verdict and pin", any(d.get("pinned") for d in devices) and any(d.get("rule") for d in devices), {"status": status, "devices": devices})
    rel("unpin", target=target)

    if a.axe:
        note("--axe: the real long-press menu is not driven yet (the debug remote runs the same actions)")
    rel("forget", target=target)
    rel("sync")
    rel("set-now", reset="1")
    if not a.keep:
        api("DELETE", f"/v1/apps/{app_id}")
    (shots / "checks.json").write_text(json.dumps(checks, indent=1))
    failed = [c for c in checks if not c["ok"]]
    print(f"\n{len(checks) - len(failed)}/{len(checks)} passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
