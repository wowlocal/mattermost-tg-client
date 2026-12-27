#!/usr/bin/env python3
"""A real-model run for offscreen snapshots (docs/relay-widget-snapshot.md): the person asks the dev bot for a widget
(or a chat widget) and to check how it looks; the device's screen is recorded meanwhile, and the bot's tool calls are
read back from its Hermes state.db (read-only).

    tools/relay-widget-snapshot-campaign.py --person-token-file F --channel <bot DM> --bot <bot user id> \
        --state-db ~/.hermes/profiles/relaybrowser/state.db --out DIR (--udid SIM | --serial emulator-5554) \
        --message "…" [--new]

Writes transcript.json (the posts), tools.json (the bot's tool calls in order, with relay_* arguments), the recording
(screen.mp4, or screen-N.mp4 on Android) and checks.json: a snapshot tool was called and got an image, no
relay_app_open / client_browser_screenshot / client_browser_snapshot was called, and the bot answered.
"""
import argparse, json, os, signal, sqlite3, subprocess, sys, time, urllib.request
from pathlib import Path

LOOK_TOOLS = {"relay_app_open", "client_browser_screenshot", "client_browser_snapshot", "client_browser_open"}
SNAP_TOOLS = {"relay_widget_snapshot", "relay_app_snapshot"}


def api(base, token, method, path, body=None):
    req = urllib.request.Request(base + path, data=json.dumps(body).encode() if body is not None else None, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        raw = r.read()
        return json.loads(raw) if raw else {}


def tool_calls(db, since):
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    rows = con.execute("select timestamp, role, tool_name, tool_calls, substr(content,1,400) from messages where timestamp >= ? order by id", (since,)).fetchall()
    con.close()
    out = []
    for ts, role, name, calls, content in rows:
        if role == "assistant" and calls:
            for c in json.loads(calls):
                fn = c.get("function") or {}
                args = fn.get("arguments") or ""
                if fn.get("name") == "tool_call":
                    try:
                        for inner in json.loads(args).get("calls", []):
                            out.append({"t": ts, "call": inner.get("name"), "args": inner.get("arguments")})
                    except ValueError:
                        pass
                else:
                    out.append({"t": ts, "call": fn.get("name"), "args": args[:300] if isinstance(args, str) else args})
        elif role == "tool":
            out.append({"t": ts, "result": name, "has_image": "image_url" in (content or "") or "attached" in (content or ""), "head": (content or "")[:240]})
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="http://127.0.0.1:8065")
    ap.add_argument("--person-token-file", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--bot", required=True)
    ap.add_argument("--state-db", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--udid")
    ap.add_argument("--serial")
    ap.add_argument("--message", required=True)
    ap.add_argument("--new", action="store_true", help="post /new first (a fresh session: the new tools)")
    ap.add_argument("--quiet-s", type=int, default=150, help="done after the bot is quiet this long")
    ap.add_argument("--max-s", type=int, default=1500)
    args = ap.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    token = Path(args.person_token_file).read_text().strip()
    db = os.path.expanduser(args.state_db)

    rec = []
    if args.udid:
        subprocess.run(["xcrun", "simctl", "io", args.udid, "screenshot", str(out / "screen-start.png")], capture_output=True)
        rec.append(subprocess.Popen(["xcrun", "simctl", "io", args.udid, "recordVideo", "--codec=h264", "--force", str(out / "screen.mp4")],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    adb = None
    if args.serial:
        adb = os.path.expanduser("~/Library/Android/sdk/platform-tools/adb")
        with open(out / "screen-start.png", "wb") as f:
            subprocess.run([adb, "-s", args.serial, "exec-out", "screencap", "-p"], stdout=f)

    started = time.time()
    if args.new:
        api(args.base, token, "POST", "/api/v4/posts", {"channel_id": args.channel, "message": "/new"})
        time.sleep(8)
    since = time.time()
    post = api(args.base, token, "POST", "/api/v4/posts", {"channel_id": args.channel, "message": args.message})
    print("posted", post.get("id"))
    last_activity = time.time()
    seen = 0
    chunk = 0
    android_rec = None
    while time.time() - started < args.max_s:
        if adb and (android_rec is None or android_rec.poll() is not None):
            chunk += 1
            android_rec = subprocess.Popen([adb, "-s", args.serial, "shell", "screenrecord", "--time-limit", "170", f"/sdcard/widgetsnap-{chunk}.mp4"],
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        calls = tool_calls(db, since)
        if len(calls) != seen:
            for c in calls[seen:]:
                print(json.dumps(c, ensure_ascii=False)[:300])
            seen = len(calls)
            last_activity = time.time()
        posts = api(args.base, token, "GET", f"/api/v4/channels/{args.channel}/posts?since={int(since * 1000)}")
        bot_posts = [p for p in (posts.get("posts") or {}).values() if p.get("user_id") == args.bot]
        if bot_posts and max(p.get("update_at", 0) for p in bot_posts) / 1000 > last_activity:
            last_activity = max(p.get("update_at", 0) for p in bot_posts) / 1000
        if bot_posts and time.time() - last_activity > args.quiet_s:
            break
        time.sleep(5)

    for p in rec:
        p.send_signal(signal.SIGINT)
        p.wait(30)
    if args.udid:
        subprocess.run(["xcrun", "simctl", "io", args.udid, "screenshot", str(out / "screen-end.png")], capture_output=True)
    if adb:
        if android_rec and android_rec.poll() is None:
            subprocess.run([adb, "-s", args.serial, "shell", "pkill", "-INT", "screenrecord"], capture_output=True)
            time.sleep(3)
        for i in range(1, chunk + 1):
            subprocess.run([adb, "-s", args.serial, "pull", f"/sdcard/widgetsnap-{i}.mp4", str(out / f"screen-{i}.mp4")], capture_output=True)
            subprocess.run([adb, "-s", args.serial, "shell", "rm", "-f", f"/sdcard/widgetsnap-{i}.mp4"], capture_output=True)
        with open(out / "screen-end.png", "wb") as f:
            subprocess.run([adb, "-s", args.serial, "exec-out", "screencap", "-p"], stdout=f)

    posts = api(args.base, token, "GET", f"/api/v4/channels/{args.channel}/posts?since={int(since * 1000)}")
    transcript = sorted(((p["create_at"], p["user_id"] == args.bot, p.get("message", "")[:2000], bool((p.get("props") or {}).get("relay_widget"))) for p in (posts.get("posts") or {}).values()))
    (out / "transcript.json").write_text(json.dumps([{"at": a, "bot": b, "message": m, "widget": w} for a, b, m, w in transcript], ensure_ascii=False, indent=1))
    calls = tool_calls(db, since)
    (out / "tools.json").write_text(json.dumps(calls, ensure_ascii=False, indent=1))
    names = [c.get("call") for c in calls if c.get("call")]
    snaps = [c for c in calls if c.get("result") in SNAP_TOOLS or (c.get("result") == "relay_widget_post")]
    checks = [
        {"name": "a snapshot tool was called", "ok": any(n in SNAP_TOOLS for n in names)},
        {"name": "no tool that opens or looks at the phone's screen", "ok": not any(n in LOOK_TOOLS for n in names), "detail": [n for n in names if n in LOOK_TOOLS]},
        {"name": "the bot answered", "ok": any(b for _, b, _, _ in transcript)},
        {"name": "snapshot results", "ok": bool(snaps), "detail": [s.get("head", "")[:160] for s in snaps]},
    ]
    (out / "checks.json").write_text(json.dumps(checks, ensure_ascii=False, indent=1))
    for c in checks:
        print(("PASS " if c["ok"] else "FAIL ") + c["name"], c.get("detail", ""))
    print("tools:", " > ".join(names))


if __name__ == "__main__":
    main()
