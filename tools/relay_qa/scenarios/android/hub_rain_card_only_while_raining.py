"""Android: a card its bot shows only while it rains: hidden when dry, it comes when the data says rain and goes when it
stops, with Smart Hub on and off (one run per state).

Owner report 2026-12-21 (rc-3, iOS; the same rules on Android): the agent's rain card, `otherwise: hide` over
`data.now == 1`, showed with `now: 0`. The exact spec and fields the agent posted. The Android lane has no debug
remote, so the starting state is the bot's (seed) and the cards are read from the screen (their descriptions)."""
META = {
    "id": "android/hub-rain-card-only-while-raining",
    "title": "Android: a show-only-while-raining Hub card follows its data (Smart Hub on and off)",
    "spec": "infra/relay-browser/relevance/SPEC.md",
    "flows": ["HUB-F4"],
    "tags": ["hub", "relevance", "android", "regression"],
    "bugs": ["HUB-RAIN-1221"],
    "surfaces": [],
    "platforms": ["android"],
}

RAIN_SPEC = {"v": 1, "track": {}, "lets": {}, "rules": [{"id": "now", "when": ["==", ["get", ["var", "data"], "now"], 1], "do": "show",
             "priority": 88, "size": "m", "reason": ["Дождь идет сейчас"]}],
             "otherwise": {"id": "otherwise", "do": "hide", "reason": ["Дождь не идет"]}, "group": None}
RAIN_TITLE = "Дождь · 16:56"
OTHER = "QA Alpha"


def fields(now):
    return {"soon": 0, "wet": now, "now": now, "title": RAIN_TITLE, "value": "идёт" if now else "нет",
            "caption": "Минск", "tone": "neutral"}


def rain(q, now):
    q.step("The bot sets the rain card's data: now = %d" % now)
    out = q.seed("hub_update", slug="qa-b", fields=fields(now))
    q.log("bot answer: visible=%s relevance=%s" % (out.get("visible"), out.get("relevance")))


def open_band(q):
    q.step("Pull the chat list down: the Hub band shows")
    q.swipe("down", at=(0.5, 0.35), distance=0.35)
    q.see(OTHER, ocr=False, timeout=8)


def run(q):
    for slug in ("qa-a", "qa-b"):
        try:
            q.seed("hub_remove", slug=slug)
        except AssertionError:
            pass
    q.seed("hub_post", slug="qa-a", title=OTHER, size="s", sizes=["s"], fields={"value": "A"})
    q.seed("hub_post", slug="qa-b", title="Дождь", size="s", sizes=["s", "m"], fields=fields(0), relevance=RAIN_SPEC)
    q.launch()
    q.seed("wait", seconds=3)
    # Smart Hub is set before the run (the lane has no debug remote in this runner: `am broadcast -a
    # org.relaychat.DEBUG_NAV --es op hub-smart --es on 0|1`), and the run is made once per state.
    q.flow_begin("HUB-F4", "rain card")
    open_band(q)
    q.not_see(RAIN_TITLE, ocr=False, timeout=3)
    q.shot("dry")
    rain(q, 1)
    q.see(RAIN_TITLE, ocr=False, timeout=15)
    q.shot("raining")
    rain(q, 0)
    q.step("The rain stopped: the card leaves the band")
    q.not_see(RAIN_TITLE, ocr=False, timeout=15)
    q.see(OTHER, ocr=False, timeout=3)
    q.launch()
    q.seed("wait", seconds=3)
    open_band(q)
    q.step("Opened again: still hidden")
    q.not_see(RAIN_TITLE, ocr=False, timeout=3)
