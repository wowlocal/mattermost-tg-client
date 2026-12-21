"""A card its bot shows only while it rains: hidden when dry, it comes when the data says rain and goes when it stops,
on the open band and after a new pull, with Smart Hub on and off.

Owner report 2026-12-21 (rc-3, «Дождь · 16:56 — нет Минск»): the agent's rain card, `otherwise: hide` over
`data.now == 1`, stayed on the chat list's band with `now: 0`. The exact spec and fields the agent posted."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import card_id, fold_band, open_band, start  # noqa: E402

META = {
    "id": "hub/rain-card-only-while-raining",
    "title": "A show-only-while-raining card hides, shows and hides again with its data (Smart Hub on and off)",
    "spec": "infra/relay-browser/relevance/SPEC.md",
    "flows": ["HUB-F4"],
    "tags": ["hub", "relevance", "regression"],
    "bugs": ["HUB-RAIN-1221"],
    "surfaces": ["relay-hub-card-"],
}

RAIN_SPEC = {"v": 1, "track": {}, "lets": {}, "rules": [{"id": "now", "when": ["==", ["get", ["var", "data"], "now"], 1], "do": "show",
             "priority": 88, "size": "m", "reason": ["Дождь идет сейчас"]}],
             "otherwise": {"id": "otherwise", "do": "hide", "reason": ["Дождь не идет"]}, "group": None}
RAIN = "qa-b"  # one of the fixed slugs (_hub_common), titled as the owner's card


def fields(now):
    return {"soon": 0, "wet": now, "now": now, "title": "Дождь · 16:56", "value": "идёт" if now else "нет",
            "caption": "Минск", "tone": "neutral"}


def rain(q, now):
    q.step("The bot sets the rain card's data: now = %d" % now)
    out = q.seed("hub_update", slug=RAIN, fields=fields(now))
    q.log("bot answer: visible=%s relevance=%s" % (out.get("visible"), out.get("relevance")))
    return out


def smart(q, on):
    q.setup("hub", do="smart", value="on" if on else "off")


def run(q):
    start(q, "qa-a")
    smart(q, True)
    q.step("The bot posts the rain card with its rule, while it is dry")
    q.seed("hub_post", slug=RAIN, title="Дождь", size="s", sizes=["s", "m"], fields=fields(0), relevance=RAIN_SPEC)
    q.seed("wait", seconds=1.5)
    for on in (True, False):
        smart(q, on)
        q.flow_begin("HUB-F4", "rain card, Smart Hub %s" % ("on" if on else "off"))
        open_band(q)
        q.see(id=card_id("qa-a"), timeout=4)
        q.not_see(id=card_id(RAIN), timeout=3)
        q.shot("dry-smart-%s" % ("on" if on else "off"))
        rain(q, 1)
        q.see(id=card_id(RAIN), timeout=12)
        q.shot("raining-smart-%s" % ("on" if on else "off"))
        rain(q, 0)
        q.step("The rain stopped: the card leaves the open band")
        q.not_see(id=card_id(RAIN), timeout=12)
        q.see(id=card_id("qa-a"), timeout=2)
        fold_band(q)
        open_band(q)
        q.step("Pulled again: still hidden")
        q.not_see(id=card_id(RAIN), timeout=3)
        fold_band(q)
    smart(q, True)
