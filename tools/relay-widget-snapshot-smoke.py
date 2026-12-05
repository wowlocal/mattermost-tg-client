#!/usr/bin/env python3
"""Smoke check of offscreen snapshots (docs/relay-widget-snapshot.md), no model: a bot's widget_snapshot,
app_snapshot and chat_widget_snapshot on the person's device through the org.relaychat.browser plugin, with the
device's screen recorded before and after each step to prove nothing showed; then the Hermes tools' Mac fallback.

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \
    tools/relay-widget-snapshot-smoke.py --user <person id> --channel <bot DM> --out DIR [--udid SIM | --serial emulator-5554]

Cases:
  1. push "snapshot-smoke" (a page, a widget at S and M that reads pushed data and calls relay.widget.ready, a
     widget that throws, and relay.agent.tell / relay.browse at load), put data
  2. widget_snapshot (both themes): PNG, every widget rendered, ready signal, the thrower's error reported
  3. widget_snapshot one widget at M, dark: one cell, size m
  4. app_snapshot (light, full): PNG, title and text, the page's relay.agent.tell and relay.browse answered
     `snapshot` (in its console), load_ms
  5. refusals: another bot's app (not_your_app, with --other-token-file), an unknown widget, theme sepia
  6. chat_widget_snapshot of a posted Telegram-format widget (iOS: the picture; Android: unsupported)
  7. the screen: a screenshot before case 2 and after case 6 are the same (nothing opened on top)
  8. --hermes: the plugin's relay_widget_snapshot / relay_app_snapshot in a CLI session (the device's answer), and
     with RELAY_SNAPSHOT_FORCE_MAC=1 the Mac render (approximate)
Writes every PNG and checks.json to --out.
"""
import argparse, base64, json, os, subprocess, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import importlib.util

_spec = importlib.util.spec_from_file_location("smoke", str(Path(__file__).resolve().parent / "relay-agent-browser-smoke.py"))
smoke = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(smoke)

PLUGIN = smoke.PLUGIN
APP = "snapshot-smoke"
checks = []


def check(name, ok, detail=""):
    checks.append({"name": name, "ok": bool(ok), "detail": str(detail)[:400]})
    print(("PASS " if ok else "FAIL ") + name + (f"  ({str(detail)[:200]})" if detail and not ok else ""))
    return ok


def b64(text):
    return base64.b64encode(text.encode()).decode()


PAGE = """<!doctype html><meta name=viewport content="width=device-width, initial-scale=1"><title>Snapshot smoke</title>
<body style="font:17px system-ui;margin:0;padding:70px 20px"><h1>Snapshot smoke</h1><p id=d>…</p>
<script>
relay.data('count').then(d => { document.getElementById('d').textContent = 'count ' + (d ? d.value.n : 'none'); });
relay.agent.tell('opened', {}).catch(e => console.warn('tell: ' + e.code));
relay.agent.ask('hi').catch(e => console.warn('ask: ' + e.code));
relay.browse('https://example.com', () => 1).catch(e => console.warn('browse: ' + e.code));
</script>"""
WIDGET = """<!doctype html><body style="margin:0;padding:12px;font:600 15px system-ui"><div>Count</div>
<div id=n style="font-size:44px;color:var(--relay-accent)">…</div><script>
relay.data('count').then(d => { document.getElementById('n').textContent = d ? d.value.n : '?'; relay.widget.ready(); });
</script>"""
BROKEN = """<!doctype html><body style="margin:0;padding:12px">broken<script>undefinedFunction()</script>"""
MANIFEST = {"widgets": [{"id": "count", "name": "Count", "entry": "count.html", "sizes": ["s", "m"], "default": "s"},
                        {"id": "broken", "name": "Broken", "entry": "broken.html", "sizes": ["s"]}]}


def png_ok(result):
    data = base64.b64decode(result.get("image_base64") or "")
    return data.startswith(b"\x89PNG"), data


def save(out, name, data):
    path = Path(out) / name
    path.write_bytes(data)
    return str(path)


def screen(args, name):
    path = Path(args.out) / name
    if args.udid:
        subprocess.run(["xcrun", "simctl", "io", args.udid, "screenshot", str(path)], capture_output=True)
    elif args.serial:
        with open(path, "wb") as f:
            subprocess.run(["adb", "-s", args.serial, "exec-out", "screencap", "-p"], stdout=f)
    else:
        return None
    return path if path.exists() else None


def same_screen(a, b):
    """The two screenshots show the same screen: compared with sips at a small size (clock and battery may change)."""
    if not a or not b:
        return None
    small = []
    for p in (a, b):
        q = Path(str(p) + ".small.bmp")
        subprocess.run(["sips", "-s", "format", "bmp", "-z", "64", "32", str(p), "--out", str(q)], capture_output=True)
        small.append(q.read_bytes()[54:] if q.exists() else b"")
    if not small[0] or len(small[0]) != len(small[1]):
        return None
    diff = sum(abs(x - y) for x, y in zip(small[0], small[1])) / len(small[0])
    return diff


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--user", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--out", default=".")
    ap.add_argument("--udid")
    ap.add_argument("--serial")
    ap.add_argument("--android", action="store_true", help="the person's device is Android (no chat widgets)")
    ap.add_argument("--other-token-file", help="a second bot's token: its widget_snapshot of this app answers not_your_app")
    ap.add_argument("--hermes", action="store_true", help="also run the Hermes tools (phone, then the Mac fallback)")
    args = ap.parse_args()
    base = os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065").rstrip("/")
    token = os.environ["RELAY_BROWSER_MM_TOKEN"]
    Path(args.out).mkdir(parents=True, exist_ok=True)

    def cmd(action, cargs, timeout=40, tok=None):
        return smoke.command(base, tok or token, args.user, args.channel, action, cargs, timeout=timeout)

    # 1. The app.
    status, apps = smoke.http(base, token, "GET", PLUGIN + f"/v1/apps?user_id={args.user}")
    app = next((a for a in apps.get("apps", []) if a.get("slug") == APP or a.get("id") == APP), None) if status == 200 else None
    if app is None:
        status, app = smoke.http(base, token, "POST", PLUGIN + "/v1/apps", {"user_id": args.user, "channel_id": args.channel, "slug": APP, "name": "Snapshot Smoke", "icon": "📷"})
        check("create app", status == 201, app)
    app_id = app["id"]
    files = {"index.html": b64(PAGE), "count.html": b64(WIDGET), "broken.html": b64(BROKEN), "relay.json": b64(json.dumps(MANIFEST))}
    status, pushed = smoke.http(base, token, "POST", PLUGIN + f"/v1/apps/{app_id}/versions", {"files": files, "message": "snapshot smoke"}, 60)
    check("push version", status == 200, pushed)
    version = (pushed.get("version") or {}).get("id")
    status, _ = smoke.http(base, token, "PUT", PLUGIN + f"/v1/apps/{app_id}/data/count", {"n": 42})
    check("put data", status == 200)
    time.sleep(3.0)

    before = screen(args, "screen-before.png")

    # 2. Every widget, both themes.
    r = cmd("widget_snapshot", {"app": app_id, "theme": "both", "version": version})
    ok, data = png_ok(r)
    check("widget_snapshot: PNG", ok, r.get("error") or r.get("outcome"))
    if ok:
        save(args.out, "widget-snapshot-both.png", data)
    widgets = r.get("widgets") or []
    check("widget_snapshot: 4 renders (2 widgets x 2 themes)", len(widgets) == 4, [(w.get("id"), w.get("theme")) for w in widgets])
    count = [w for w in widgets if w.get("id") == "count"]
    check("count widget ready by signal", count and all(w.get("ready") == "signal" for w in count), count)
    broken = [w for w in widgets if w.get("id") == "broken"]
    check("broken widget reports its error", broken and any("undefinedFunction" in " ".join(w.get("errors") or []) for w in broken), broken)
    check("rendered on the phone", r.get("rendered_on") == "phone", r.get("rendered_on"))
    check("claimed with the feature", "widget_snapshot" in (r.get("_client_features") or []), r.get("_client_features"))

    # 3. One widget at M, dark.
    r = cmd("widget_snapshot", {"app": app_id, "widget": "count", "size": "m", "theme": "dark"})
    ok, data = png_ok(r)
    if ok:
        save(args.out, "widget-snapshot-count-m-dark.png", data)
    ws = r.get("widgets") or []
    check("one widget at M dark", ok and len(ws) == 1 and ws[0].get("size") == "m" and ws[0].get("theme") == "dark", ws)

    # 4. The page.
    r = cmd("app_snapshot", {"app": app_id, "theme": "light", "full": True})
    ok, data = png_ok(r)
    if ok:
        save(args.out, "app-snapshot.png", data)
    page = r.get("page") or {}
    check("app_snapshot: PNG and title", ok and page.get("title") == "Snapshot smoke", page.get("title") or r.get("error"))
    check("app_snapshot: visible text", "count 42" in (page.get("text") or ""), page.get("text"))
    console = " ".join(page.get("console") or [])
    check("snapshot page: relay.agent.tell refused", "tell: snapshot" in console, console)
    check("snapshot page: relay.agent.ask refused", "ask: snapshot" in console, console)
    check("snapshot page: relay.browse refused", "browse: snapshot" in console, console)

    # 5. Refusals.
    r = cmd("widget_snapshot", {"app": app_id, "widget": "nope"})
    check("unknown widget: bad_args", r.get("error") == "bad_args", r)
    r = cmd("widget_snapshot", {"app": app_id, "theme": "sepia"})
    check("bad theme: bad_args", r.get("error") == "bad_args", r)
    if args.other_token_file:
        other = Path(args.other_token_file).read_text().strip()
        r = cmd("widget_snapshot", {"app": app_id}, tok=other)
        # The plugin refuses a bot outside the channel (forbidden); one inside it gets not_your_app from the device.
        check("another bot's app: refused", r.get("error") in ("not_your_app", "app_not_found", "forbidden"), r.get("error"))

    # 6. A chat widget.
    html = ("<style>body{margin:0;padding:10px 12px}b{color:var(--tg-theme-accent-text-color)}</style><div id=o></div><script>"
            "const TW=window.TelegramWidget;function st(){try{return JSON.parse(TW&&TW.publicData)||{}}catch(e){return{}}}"
            "function render(){const s=st();o.innerHTML='<b>'+(s.q||'?')+'</b><br>'+(s.o||[]).join(' · ')}"
            "render();TW&&TW.ready()</script>")
    status, posted = smoke.http(base, token, "POST", PLUGIN + "/v2/widgets", {"channel_id": args.channel, "message": "Snapshot smoke widget",
                                                                              "html": html, "public_data": json.dumps({"q": "Lunch?", "o": ["Pizza", "Sushi"]})})
    post_id = posted.get("post_id")
    check("post a chat widget", status in (200, 201) and post_id, posted)
    if post_id:
        time.sleep(2.0)
        r = cmd("chat_widget_snapshot", {"post_id": post_id, "theme": "both"})
        if args.android:
            check("Android: chat widget unsupported", r.get("error") == "unsupported", r.get("error"))
        else:
            ok, data = png_ok(r)
            if ok:
                save(args.out, "chat-widget-snapshot.png", data)
            w = r.get("widget") or {}
            check("chat_widget_snapshot: PNG, running", ok and w.get("running") is True, r.get("error") or w)

    # 7. The screen stayed put.
    after = screen(args, "screen-after.png")
    diff = same_screen(before, after)
    if diff is not None:
        check("the person's screen did not change (mean pixel diff < 3)", diff < 3.0, f"diff {diff:.2f}")

    # 8. The Hermes tools.
    if args.hermes:
        sys.path.insert(0, str(Path(__file__).resolve().parent / "hermes-relay-browser"))
        os.environ["RELAY_BROWSER_USER_ID"] = args.user
        os.environ["RELAY_BROWSER_CHANNEL_ID"] = args.channel
        os.environ["RELAY_BROWSER_MM_URL"] = base
        from relay_browser import snapshots
        out = snapshots.relay_widget_snapshot({"app": app_id})
        s = json.loads(out["text_summary"]) if isinstance(out, dict) else json.loads(out)
        check("hermes relay_widget_snapshot: phone picture", isinstance(out, dict) and s.get("rendered_on") == "phone", s.get("error") or s.get("rendered_on"))
        snapshots._phone = lambda *a, **k: (None, "forced for the smoke")
        for name, fn, a in (("widget", snapshots.relay_widget_snapshot, {"app": app_id}), ("page", snapshots.relay_app_snapshot, {"app": app_id}),
                            ("chat", snapshots.relay_widget_snapshot, {"post_id": post_id} if post_id else None)):
            if a is None:
                continue
            out = fn(a)
            s = json.loads(out["text_summary"]) if isinstance(out, dict) else json.loads(out)
            ok = isinstance(out, dict) and s.get("approximate") is True and s.get("rendered_on") == "mac"
            check(f"hermes Mac fallback ({name}): approximate picture", ok, s.get("error") or s.get("detail"))
            if ok:
                url = next(c for c in out["content"] if c["type"] == "image_url")["image_url"]["url"]
                save(args.out, f"mac-{name}.png", base64.b64decode(url.split(",", 1)[1]))

    (Path(args.out) / "checks.json").write_text(json.dumps(checks, indent=1))
    failed = [c for c in checks if not c["ok"]]
    print(f"\n{len(checks) - len(failed)}/{len(checks)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
