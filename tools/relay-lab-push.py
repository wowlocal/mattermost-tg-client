#!/usr/bin/env python3
"""Pushes app folders (the Relay Lab's mock format, RelayLab/MockApps/<id>/) to a person through the
org.relaychat.browser plugin, as a bot: the apps then reach Relay and the Lab's server mode as any bot's apps do
(docs/relay-agent-browser.md, "Bot apps").

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \
    tools/relay-lab-push.py --user <person id> [--channel <DM id>] RelayLab/MockApps/tap-counter ...

A folder's files become a version (POST /v1/apps/{id}/versions), except lab.json ({name, icon, color}: the app) and
data.json ({key: value}: PUT /v1/apps/{id}/data/{key}). The app is made the first time (POST /v1/apps with the
folder's name as the slug) and found again by its slug later. Without --channel the bot's DM with the person is used
(made if needed). The token is never printed.
"""
import argparse, base64, json, os, sys, urllib.error, urllib.request

PLUGIN = "/plugins/org.relaychat.browser"


def http(base, token, method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base.rstrip("/") + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read() or b"{}"
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"raw": raw[:300].decode(errors="replace")}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--user", required=True, help="the person's user id")
    ap.add_argument("--channel", help="a channel the bot and the person share (default: their DM)")
    ap.add_argument("folders", nargs="+")
    a = ap.parse_args()
    base, token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
    status, me = http(base, token, "GET", "/api/v4/users/me")
    if status != 200:
        sys.exit(f"the token does not sign in: {status}")
    channel = a.channel
    if not channel:
        status, dm = http(base, token, "POST", "/api/v4/channels/direct", [me["id"], a.user])
        if status not in (200, 201):
            sys.exit(f"no DM with {a.user}: {status} {dm}")
        channel = dm["id"]
    status, listing = http(base, token, "GET", PLUGIN + f"/v1/apps?user_id={a.user}")
    if status != 200:
        sys.exit(f"GET /v1/apps: {status} {listing}")
    existing = {app.get("slug") or app["id"]: app for app in listing.get("apps", [])}
    for folder in a.folders:
        folder = os.path.abspath(folder)
        # The slug asked for; the plugin's id may differ (ids are never given out twice: mac-status-2).
        slug = os.path.basename(folder.rstrip("/"))
        meta, data, files = {}, None, {}
        for root, _, names in os.walk(folder):
            for name in names:
                if name.startswith("."):
                    continue
                path = os.path.join(root, name)
                rel = os.path.relpath(path, folder)
                raw = open(path, "rb").read()
                if rel == "lab.json":
                    meta = json.loads(raw)
                elif rel == "data.json":
                    data = json.loads(raw)
                else:
                    files[rel] = base64.b64encode(raw).decode()
        app = existing.get(slug)
        if app is None:
            body = {"user_id": a.user, "channel_id": channel, "slug": slug, "name": meta.get("name", slug)}
            for key in ("icon", "color"):
                if meta.get(key):
                    body[key] = meta[key]
            status, app = http(base, token, "POST", PLUGIN + "/v1/apps", body)
            if status not in (200, 201):
                sys.exit(f"POST /v1/apps {slug}: {status} {app}")
        app_id = app["id"]
        status, version = http(base, token, "POST", PLUGIN + f"/v1/apps/{app_id}/versions",
                               {"files": files, "message": "relay-lab-push"})
        if status not in (200, 201):
            sys.exit(f"POST versions {app_id}: {status} {version}")
        line = f"{app_id}: version {(version.get('version') or {}).get('id')} ({len(files)} files)"
        if version.get("warnings"):
            line += f", warnings {version['warnings']}"
        for key, value in (data or {}).items():
            status, out = http(base, token, "PUT", PLUGIN + f"/v1/apps/{app_id}/data/{key}", value)
            if status not in (200, 201):
                sys.exit(f"PUT data {app_id}/{key}: {status} {out}")
            line += f", data {key}"
        print(line)
    print(f"channel {channel}")


if __name__ == "__main__":
    main()
