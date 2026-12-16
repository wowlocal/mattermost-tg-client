"""HOME-F5 in v1 — a live home card is not offered: Relay does not run an app's widget for a home card yet (HOME-010,
rc-2: a stat card bound live kept the bot's placeholder for good). The bot is told so instead of promising a card the
phone keeps current: the Hermes plugin refuses `live` before sending, and the server refuses it too (a bot that calls
the route directly). Phone-refreshed home cards are backlog (docs/relay-home-widgets.md, "Not yet supported")."""

META = {
    "id": "home-widgets/live-card",
    "title": "A live home card is refused in v1 (plugin and server), so the bot never promises one",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F5"],
    "tags": ["home-widgets", "regression"],
    "bugs": ["HOME-010"],
}

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import open_bot_chat  # noqa: E402

RELAY_JSON = '{"page": false, "widgets": [{"id": "clock", "name": "Clock", "entry": "clock.html", "sizes": ["s", "m"], ' \
             '"default": "s"}]}'
CLOCK_HTML = "<!doctype html><html><body><div id=\"v\">…</div></body></html>"


def run(q):
    q.seed("home_reset")
    app = q.seed("app_push", slug="hw-live", name="HW Live", files={"relay.json": RELAY_JSON, "clock.html": CLOCK_HTML},
                 icon="⏱")["app"]
    live = {"app": app, "widget": "clock", "every": "15m"}
    q.flow_begin("HOME-F5", "the bot asks for a live home card")
    refused = None
    try:
        q.seed("home_post", slug="live", title="Проверка", template="stat", fields={"value": "T--:--", "caption": "бот"},
               visual="⏱", live=live)
    except AssertionError as e:  # seed.SeedError
        refused = str(e)
    q.log("plugin: %s" % refused)
    q.check(bool(refused) and "live is not supported" in refused, "the Hermes plugin refuses live: %r" % refused)
    raw = q.seed("home_post_raw", body={"slug": "live", "title": "Проверка", "template": "stat",
                                        "fields": {"value": "T--:--"}, "live": live})
    q.log("server: %s" % raw)
    q.check(raw["status"] == 400 and "live is not supported" in str(raw["body"]),
            "the server refuses live: %r" % raw)
    q.check("live" not in q.seed("home_list")["slugs"], "no live card was made")
    # What the person sees: no announcement with «На экран «Домой»» for a card that would never update.
    q.launch()
    open_bot_chat(q)
    q.not_see("Проверка", ocr="only", timeout=3)
    q.shot("chat-no-live-card")
