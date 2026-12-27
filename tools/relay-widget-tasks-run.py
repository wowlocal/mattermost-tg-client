#!/usr/bin/env python3
"""App tasks on mmdev (docs/relay-widget-tasks.md): set up and watch a run of the Coffee demo app.

    tools/relay-widget-tasks-run.py push   --bot-token-file F --person carol [--channel <DM id>] [--confirm before_payment|none]
    tools/relay-widget-tasks-run.py watch  --bot-token-file F --app coffee-<person> [--for 900]
    tools/relay-widget-tasks-run.py orders [--shop http://127.0.0.1:8931]

push: creates (or updates) the app "Coffee" for the person in the bot's DM with them, pushes
tools/relay-widget-tasks-demo/coffee, and stores the task's config in the app's data (task.buy-beans).
watch: prints the app's tasks as they change (state, progress, result, the app's last_order), until a task ends.
orders: the fake shop's orders.
"""

from __future__ import annotations

import argparse
import base64
import json
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEMO = ROOT / "tools" / "relay-widget-tasks-demo" / "coffee"
PLUGIN = "/plugins/org.relaychat.browser"


def call(base, token, method, path, body=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method, headers={
        "Authorization": f"Bearer {token}", "Content-Type": "application/json", "X-Requested-With": "XMLHttpRequest"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except Exception:
            return e.code, {}


def push(args):
    token = Path(args.bot_token_file).read_text().strip()
    base = args.server
    status, me = call(base, token, "GET", "/api/v4/users/me")
    status, person = call(base, token, "GET", f"/api/v4/users/username/{args.person}")
    channel = args.channel
    if not channel:
        status, dm = call(base, token, "POST", "/api/v4/channels/direct", [me["id"], person["id"]])
        channel = dm["id"]
    slug = f"coffee-{args.person}"
    status, app = call(base, token, "GET", PLUGIN + f"/v1/apps/{slug}")
    if status != 200 or app.get("deleted"):
        status, app = call(base, token, "POST", PLUGIN + "/v1/apps", {"user_id": person["id"], "channel_id": channel,
                                                                    "name": "Coffee", "slug": slug, "icon": "☕",
                                                                    "color": "#7a4b2a"})
        print("create", status, app.get("id"), app.get("error"))
    files = {p.name: base64.b64encode(p.read_bytes()).decode() for p in DEMO.iterdir() if p.is_file()}
    status, pushed = call(base, token, "POST", PLUGIN + f"/v1/apps/{app['id']}/versions",
                          {"files": files, "base_version": app.get("head") or "", "message": "Coffee: Buy beans task"})
    print("push", status, pushed.get("head"), pushed.get("warnings") or "", pushed.get("error") or "")
    config = {"title": "🛒 Buying coffee beans", "url": args.shop + "/", "confirm": args.confirm,
              "details": {"product": "Ethiopia Guji", "quantity": 2, "grind": "Whole bean"}}
    status, _ = call(base, token, "PUT", PLUGIN + f"/v1/apps/{app['id']}/data/task.buy-beans", config)
    print("config", status, json.dumps(config, ensure_ascii=False))


def watch(args):
    token = Path(args.bot_token_file).read_text().strip()
    base = args.server
    seen = {}
    end = time.time() + args.for_s
    while time.time() < end:
        status, out = call(base, token, "GET", PLUGIN + f"/v2/app-tasks?app_id={args.app}")
        for t in out.get("tasks") or []:
            key = (t["id"], t.get("version"))
            if key in seen:
                continue
            seen[key] = True
            print(time.strftime("%H:%M:%S"), t["id"][:8], t["state"], "|", t.get("progress") or "", "|",
                  json.dumps(t.get("result") or {}, ensure_ascii=False), t.get("error") or "", flush=True)
            if t["state"] in ("done", "failed", "cancelled") and t.get("version", 0) > 1:
                status, data = call(base, token, "GET", PLUGIN + f"/v1/apps/{args.app}/data")
                print("data:", json.dumps({k: v for k, v in (data.get("items") or data).items()
                                          if k in ("last_order", "buy_status")}, ensure_ascii=False)[:600], flush=True)
                if args.until_end:
                    return
        time.sleep(1.0)


def orders(args):
    with urllib.request.urlopen(args.shop + "/api/orders", timeout=10) as r:
        print(json.dumps(json.loads(r.read()), ensure_ascii=False, indent=1))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["push", "watch", "orders"])
    ap.add_argument("--server", default="http://127.0.0.1:8065")
    ap.add_argument("--bot-token-file")
    ap.add_argument("--person", default="carol")
    ap.add_argument("--channel", default="")
    ap.add_argument("--confirm", default="before_payment")
    ap.add_argument("--shop", default="http://127.0.0.1:8931")
    ap.add_argument("--app", default="coffee-carol")
    ap.add_argument("--for", dest="for_s", type=int, default=900)
    ap.add_argument("--until-end", action="store_true")
    args = ap.parse_args()
    {"push": push, "watch": watch, "orders": orders}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
