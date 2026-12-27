"""Typing in a bot's DM: the «Apps» pill folds to its icon, as Telegram's bot menu button does, so the text field
keeps Telegram's width (QA chat bug CHAT-018: short messages wrapped to eight lines beside the pill)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import focus_composer, open_bot_dm  # noqa: E402

META = {
    "id": "chat/composer-apps-collapses",
    "title": "The Apps pill folds to its icon while typing in a bot DM",
    "spec": "docs/relay-nav-activity-hub.md",
    "flows": ["CHAT-COMPOSER-1"],
    "tags": ["chat", "regression"],
    "bugs": ["CHAT-018"],
    # The pill shows only in a DM with a bot that has apps for this person (docs/relay-nav-activity-hub.md §4.2).
    # The scenario was written on an account that had the dev bot's apps; qa-rc has none until the bot publishes one.
    "seed": [{"op": "app_push", "slug": "qa-composer-app", "name": "QA Notes",
              "files": {"index.html": "<!doctype html><title>QA Notes</title><h1>QA Notes</h1>"}},
             {"op": "wait", "seconds": 2.0}],
}


def run(q):
    q.flow_begin("CHAT-COMPOSER-1", "type in the bot DM's composer")
    open_bot_dm(q)
    apps = q.find(id="relay-composer-apps")
    q.check(bool(apps) and apps[0].w > 60, "the Apps pill is labelled while nothing is typed")
    q.shot("composer-empty")
    focus_composer(q)
    q.paste("Put the cheapest RTX 5070 into the cart and stop before checkout.")
    apps = q.find(id="relay-composer-apps")
    q.check(bool(apps) and apps[0].w <= 48, "while typing the Apps button is its 40 pt icon (%s)" % (apps[0].w if apps else "missing"))
    q.shot("composer-typed")
    q.clear(200)
