#!/usr/bin/env python3
"""A scripted "fake bot" for the Hub (docs/relay-nav-activity-hub.md §5, §6): posts, updates, removes and lists Hub
widgets against a Mattermost server with a bot's token, through the Hermes plugin's own tools and templates
(tools/hermes-relay-browser/relay_browser/hub.py), so a smoke test drives exactly what a bot does.

    tools/relay-hub-bot.py --url https://mm.example --token $BOT_TOKEN --user carol --channel dm \\
        post --slug build --title "CI main" --template stat --fields '{"value": 42, "unit": "tests", "tone": "ok"}'
    tools/relay-hub-bot.py ... update --slug build --fields '{"value": 43, "spark": [40, 41, 43]}'
    tools/relay-hub-bot.py ... post --slug pressure --title Pressure --fields '{"value": 1}' --live zont/pressure
    tools/relay-hub-bot.py ... remove --slug build
    tools/relay-hub-bot.py ... list
    tools/relay-hub-bot.py html --template progress          # the template's widget HTML (no server)

--user is a user id or a username; --channel is a channel id or "dm" (the bot's DM with the person). --url and --token
default to $RELAY_HUB_URL / $RELAY_HUB_TOKEN. Prints the tool's JSON result; exits 1 when it says ok: false.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

HERMES_PLUGIN_DIR = Path(__file__).resolve().parent / "hermes-relay-browser"
if str(HERMES_PLUGIN_DIR) not in sys.path:
    sys.path.insert(0, str(HERMES_PLUGIN_DIR))

from relay_browser import hub  # noqa: E402

ID_RE = re.compile(r"^[a-z0-9]{26}$")


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Post, update, remove and list Relay Hub widgets as a bot.")
    p.add_argument("--url", default=os.getenv("RELAY_HUB_URL", ""), help="Mattermost URL ($RELAY_HUB_URL)")
    p.add_argument("--token", default=os.getenv("RELAY_HUB_TOKEN", ""), help="the bot's token ($RELAY_HUB_TOKEN)")
    p.add_argument("--user", default="", help="the person: user id or username")
    p.add_argument("--channel", default="dm", help="channel id, or dm (the bot's DM with the person; default)")
    sub = p.add_subparsers(dest="command", required=True)

    def meta(sp, slug_required=True):
        sp.add_argument("--slug", required=slug_required)
        sp.add_argument("--title")
        sp.add_argument("--size", choices=hub.SIZES)
        sp.add_argument("--sizes", help="s,m")
        sp.add_argument("--link", help="chat | https://… | post:<id> | app:<id>[/path] | JSON")
        sp.add_argument("--expires-in", help="seconds or 30m / 2h / 1d")
        sp.add_argument("--stale-after", help="seconds or 15m / 1h")
        sp.add_argument("--relevance", help="JSON object")
        sp.add_argument("--visual", help='{"icon": "📦"} | {"chart": "ring"} | ring | 📦 | none')
        sp.add_argument("--live", help='a live card\'s source: {"app": "<id>", "widget": "<id>", "every": "15m"} | app/widget | none (update)')

    post = sub.add_parser("post", help="create or replace a widget")
    meta(post)
    post.add_argument("--template", choices=hub.TEMPLATES)
    post.add_argument("--fields", help="JSON object")
    post.add_argument("--html", help="raw html: a file path, or - for stdin")
    post.add_argument("--data", help="JSON value (raw html widgets)")
    post.add_argument("--after-removal", action="store_true")

    update = sub.add_parser("update", help="change a widget (fields are merged)")
    meta(update)
    update.add_argument("--template", choices=hub.TEMPLATES)
    update.add_argument("--fields", help="JSON object (only the keys that change; null drops one)")
    update.add_argument("--html", help="raw html: a file path, or - for stdin")
    update.add_argument("--data", help="JSON value (raw html widgets)")

    remove = sub.add_parser("remove", help="remove a widget")
    remove.add_argument("--slug", required=True)

    sub.add_parser("list", help="this bot's widgets for the person, muted, removed slugs")

    html = sub.add_parser("html", help="print a template's widget HTML (no server)")
    html.add_argument("--template", choices=hub.TEMPLATES, required=True)
    return p


def _json_or_text(value: str | None):
    if value is None:
        return None
    try:
        return json.loads(value)
    except ValueError:
        return value


def _read_html(value: str | None, stdin=None) -> str | None:
    if value is None:
        return None
    if value == "-":
        return (stdin or sys.stdin).read()
    path = Path(value).expanduser()
    if path.exists():
        return path.read_text()
    return value  # inline html


def tool_args(ns: argparse.Namespace, stdin=None) -> dict:
    """The Hermes tool's arguments from the command line (absent options left out)."""
    out: dict = {}
    for key in ("slug", "title", "size", "sizes", "link", "expires_in", "stale_after", "template", "visual", "live"):
        value = getattr(ns, key, None)
        if value not in (None, ""):
            out[key] = value
    for key in ("fields", "data", "relevance"):
        value = getattr(ns, key, None)
        if value is not None:
            out[key] = _json_or_text(value)
    html = _read_html(getattr(ns, "html", None), stdin)
    if html is not None:
        out["html"] = html
    if getattr(ns, "after_removal", False):
        out["after_removal"] = True
    return out


def resolve_target(url: str, token: str, user: str, channel: str, request=None) -> tuple[str, str, str | None]:
    """(user id, channel id, problem): a username is looked up; channel "dm" is the bot's DM with the person."""
    request = request or hub._request
    base = url.rstrip("/")
    user = user.strip().lstrip("@")
    if not user:
        return "", "", "--user is required (a user id or username)"
    if not ID_RE.match(user):
        status, body = request("GET", f"{base}/api/v4/users/username/{user}", token, None, 15)
        if status != 200 or not body.get("id"):
            return "", "", f"no user {user} (HTTP {status})"
        user = body["id"]
    channel = channel.strip()
    if channel.lower() in ("", "dm"):
        status, me = request("GET", f"{base}/api/v4/users/me", token, None, 15)
        if status != 200 or not me.get("id"):
            return "", "", f"the token does not work (HTTP {status})"
        # Mattermost's direct channel takes a JSON list body; the plugin's _request sends any JSON value.
        status, body = request("POST", f"{base}/api/v4/channels/direct", token, [me["id"], user], 15)
        if status not in (200, 201) or not body.get("id"):
            return "", "", f"cannot open the bot's DM with {user} (HTTP {status})"
        channel = body["id"]
    elif not ID_RE.match(channel):
        return "", "", "--channel is a channel id or dm"
    return user, channel, None


def use_target(url: str, token: str, user: str, channel: str) -> None:
    """Points the Hermes plugin at the server and the person (the plugin's test overrides, outside a Hermes session)."""
    os.environ.pop("HERMES_SESSION_PLATFORM", None)
    os.environ["RELAY_BROWSER_MM_URL"] = url.rstrip("/")
    os.environ["RELAY_BROWSER_MM_TOKEN"] = token
    os.environ["RELAY_BROWSER_USER_ID"] = user
    os.environ["RELAY_BROWSER_CHANNEL_ID"] = channel


TOOLS = {"post": hub.relay_hub_post, "update": hub.relay_hub_update, "remove": hub.relay_hub_remove,
         "list": hub.relay_hub_list}


def main(argv: list[str] | None = None, stdout=None, stdin=None) -> int:
    stdout = stdout or sys.stdout
    ns = parser().parse_args(argv)
    if ns.command == "html":
        stdout.write(hub.render_template(ns.template) + "\n")
        return 0
    if not ns.url or not ns.token:
        stdout.write(json.dumps({"ok": False, "error": "bad_args", "detail": "--url and --token (or $RELAY_HUB_URL / $RELAY_HUB_TOKEN) are required"}) + "\n")
        return 2
    user, channel, problem = resolve_target(ns.url, ns.token, ns.user, ns.channel)
    if problem:
        stdout.write(json.dumps({"ok": False, "error": "bad_target", "detail": problem}) + "\n")
        return 2
    use_target(ns.url, ns.token, user, channel)
    result = json.loads(TOOLS[ns.command](tool_args(ns, stdin)))
    stdout.write(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
