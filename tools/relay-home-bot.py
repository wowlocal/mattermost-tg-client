#!/usr/bin/env python3
"""A scripted "fake bot" for Home Screen widgets (docs/relay-home-widgets.md): posts, updates, removes and lists a
person's home cards against a Mattermost server with a bot's token, through the Hermes plugin's own tools
(tools/hermes-relay-browser/relay_browser/home_widgets.py), so QA setup drives exactly what a bot does.

    tools/relay-home-bot.py --url http://127.0.0.1:8065 --token $BOT_TOKEN --user widgets \\
        post --slug parcel --title "Посылка DHL" --template progress \\
        --fields '{"steps": ["Отправлена", "Сортировка", "В пути", "Доставлена"], "current": 2}' --visual 📦
    tools/relay-home-bot.py ... update --slug parcel --fields '{"current": 3}'
    tools/relay-home-bot.py ... post --slug pb --title Пиклбол --template scoreboard \\
        --fields '{"sides": [{"name": "Мы", "score": 0}, {"name": "Они", "score": 0}]}'
    tools/relay-home-bot.py ... remove --slug parcel
    tools/relay-home-bot.py ... list

--user is a user id or a username; --channel is a channel id or "dm" (the bot's DM with the person, the default).
--url and --token default to $RELAY_HUB_URL / $RELAY_HUB_TOKEN. Prints the tool's JSON result; exits 1 when it says
ok: false. The token is never printed.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
HERMES_PLUGIN_DIR = HERE / "hermes-relay-browser"
if str(HERMES_PLUGIN_DIR) not in sys.path:
    sys.path.insert(0, str(HERMES_PLUGIN_DIR))

from relay_browser import home_widgets  # noqa: E402

# The Hub helper's target resolution (user name → id, "dm" → the bot's DM) and the plugin's test overrides.
_spec = importlib.util.spec_from_file_location("relay_hub_bot", HERE / "relay-hub-bot.py")
hub_bot = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(hub_bot)

TOOLS = {
    "post": home_widgets.relay_home_widget_post,
    "update": home_widgets.relay_home_widget_update,
    "remove": home_widgets.relay_home_widget_remove,
    "list": home_widgets.relay_home_widget_list,
}


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Post, update, remove and list Relay home cards as a bot.")
    p.add_argument("--url", default=os.getenv("RELAY_HUB_URL", ""))
    p.add_argument("--token", default=os.getenv("RELAY_HUB_TOKEN", ""))
    p.add_argument("--user", default="")
    p.add_argument("--channel", default="dm")
    sub = p.add_subparsers(dest="command", required=True)
    for name in ("post", "update"):
        sp = sub.add_parser(name)
        sp.add_argument("--slug", required=True)
        sp.add_argument("--title")
        sp.add_argument("--template", choices=home_widgets.TEMPLATES)
        sp.add_argument("--fields", help="JSON object")
        sp.add_argument("--visual", help='{"icon": "📦"} | 📦 | none')
        sp.add_argument("--link", help="chat | https://… | app:<id>[/path] | JSON")
        sp.add_argument("--stale-after")
        sp.add_argument("--expires-in")
        sp.add_argument("--announce", choices=("yes", "no"))
    rm = sub.add_parser("remove")
    rm.add_argument("--slug", required=True)
    sub.add_parser("list")
    return p


def tool_args(ns) -> dict:
    args: dict = {}
    for key in ("slug", "title", "template", "visual", "link", "stale_after", "expires_in"):
        value = getattr(ns, key, None)
        if value is not None:
            args[key] = value
    if getattr(ns, "fields", None):
        args["fields"] = json.loads(ns.fields)
    if getattr(ns, "announce", None):
        args["announce"] = ns.announce == "yes"
    return args


def main(argv: list[str] | None = None) -> int:
    ns = parser().parse_args(argv)
    if not ns.url or not ns.token:
        print(json.dumps({"ok": False, "error": "bad_args", "detail": "--url and --token are required"}))
        return 2
    user, channel, problem = hub_bot.resolve_target(ns.url, ns.token, ns.user, ns.channel)
    if problem:
        print(json.dumps({"ok": False, "error": "bad_target", "detail": problem}))
        return 2
    hub_bot.use_target(ns.url, ns.token, user, channel)
    raw = TOOLS[ns.command](tool_args(ns))
    result = json.loads(raw) if isinstance(raw, str) else raw
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
