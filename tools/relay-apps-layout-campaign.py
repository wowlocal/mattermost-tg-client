#!/usr/bin/env python3
"""A real-model run for the Apps tab's layout (docs/relay-apps-layout.md): the person asks the dev bot to arrange
their Apps tab; the device's screen is recorded meanwhile, the bot's tool calls are read back from its Hermes state.db
(read-only), and the bot's layout is read back from the plugin (with the person's session) before and after.

    tools/relay-apps-layout-campaign.py --person-token-file F --channel <bot DM> --bot <bot user id> \
        --state-db ~/.hermes/profiles/relaybrowser/state.db --out DIR (--udid SIM | --serial emulator-5554) \
        --message "…" [--new]

Writes transcript.json, tools.json, the recording (screen.mp4, or screen-N.mp4 on Android), layout-before.json,
layout-after.json and checks.json: relay_apps_layout was called (get, then set), a new revision exists, and the bot
answered.
"""
import argparse, json, os, signal, sqlite3, subprocess, sys, time, urllib.request
from pathlib import Path

PLUGIN = "/plugins/org.relaychat.browser"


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
    ap.add_argument("--also-udid", help="a second simulator (the phone beside the iPad): screenshots and a recording too")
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
    sims = [(u, suffix) for u, suffix in ((args.udid, ""), (args.also_udid, "-2")) if u]
    for udid, suffix in sims:
        subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", str(out / f"screen{suffix}-start.png")], capture_output=True)
        rec.append(subprocess.Popen(["xcrun", "simctl", "io", udid, "recordVideo", "--codec=h264", "--force", str(out / f"screen{suffix}.mp4")],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    adb = None
    if args.serial:
        adb = os.path.expanduser("~/Library/Android/sdk/platform-tools/adb")
        with open(out / "screen-start.png", "wb") as f:
            subprocess.run([adb, "-s", args.serial, "exec-out", "screencap", "-p"], stdout=f)

    def layouts():
        try:
            return api(args.base, token, "GET", PLUGIN + "/v1/layout").get("layouts") or []
        except Exception as e:  # noqa: BLE001
            return [{"error": str(e)}]

    before = layouts()
    (out / "layout-before.json").write_text(json.dumps(before, ensure_ascii=False, indent=1))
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
            android_rec = subprocess.Popen([adb, "-s", args.serial, "shell", "screenrecord", "--time-limit", "170", f"/sdcard/appslayout-{chunk}.mp4"],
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
    for udid, suffix in sims:
        subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", str(out / f"screen{suffix}-end.png")], capture_output=True)
    if adb:
        if android_rec and android_rec.poll() is None:
            subprocess.run([adb, "-s", args.serial, "shell", "pkill", "-INT", "screenrecord"], capture_output=True)
            time.sleep(3)
        for i in range(1, chunk + 1):
            subprocess.run([adb, "-s", args.serial, "pull", f"/sdcard/appslayout-{i}.mp4", str(out / f"screen-{i}.mp4")], capture_output=True)
            subprocess.run([adb, "-s", args.serial, "shell", "rm", "-f", f"/sdcard/appslayout-{i}.mp4"], capture_output=True)
        with open(out / "screen-end.png", "wb") as f:
            subprocess.run([adb, "-s", args.serial, "exec-out", "screencap", "-p"], stdout=f)

    posts = api(args.base, token, "GET", f"/api/v4/channels/{args.channel}/posts?since={int(since * 1000)}")
    transcript = sorted(((p["create_at"], p["user_id"] == args.bot, p.get("message", "")[:2000], bool((p.get("props") or {}).get("relay_widget"))) for p in (posts.get("posts") or {}).values()))
    (out / "transcript.json").write_text(json.dumps([{"at": a, "bot": b, "message": m, "widget": w} for a, b, m, w in transcript], ensure_ascii=False, indent=1))
    calls = tool_calls(db, since)
    (out / "tools.json").write_text(json.dumps(calls, ensure_ascii=False, indent=1))
    names = [c.get("call") for c in calls if c.get("call")]
    layout_calls = [c for c in calls if c.get("call") == "relay_apps_layout"]
    def action(c):
        args = c.get("args")
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except ValueError:
                return "set" if '"action": "set"' in args or "'action': 'set'" in args else "get"
        return (args or {}).get("action") or "get"
    sets = [c for c in layout_calls if action(c) == "set"]
    def target(c):
        args = c.get("args")
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except ValueError:
                return "?"
        return (args or {}).get("target") or "all"
    generates = [c for c in layout_calls if action(c) == "generate"]
    after = layouts()
    (out / "layout-after.json").write_text(json.dumps(after, ensure_ascii=False, indent=1))
    rev = lambda ls: max([l.get("rev", 0) for l in ls if l.get("bot") == args.bot] or [0])
    checks = [
        {"name": "relay_apps_layout was called", "ok": bool(layout_calls)},
        {"name": "it read the layout first (get before set)", "ok": bool(layout_calls) and action(layout_calls[0]) == "get"},
        {"name": "it set or generated a layout", "ok": bool(sets) or bool(generates), "detail": [str(c.get("args"))[:300] for c in sets + generates]},
        {"name": "the bot's revision went up on the server", "ok": rev(after) > rev(before), "detail": [rev(before), rev(after)]},
        {"name": "the bot answered", "ok": any(b for _, b, _, _ in transcript)},
        {"name": "targets it set (info)", "ok": True, "detail": [target(c) for c in sets]},
        {"name": "generate calls (info)", "ok": True, "detail": [target(c) for c in generates]},
    ]
    (out / "checks.json").write_text(json.dumps(checks, ensure_ascii=False, indent=1))
    for c in checks:
        print(("PASS " if c["ok"] else "FAIL ") + c["name"], c.get("detail", ""))
    print("tools:", " > ".join(names))


if __name__ == "__main__":
    main()
