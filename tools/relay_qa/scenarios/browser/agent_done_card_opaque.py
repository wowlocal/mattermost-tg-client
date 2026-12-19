"""The agent's finished-task card («✓ N шагов · M с», Закрыть / В чат) over the watched agent page is opaque, as
Telegram's panels are: the page under it never shows through, from the moment it appears (coordinator, rc-3: page text
«Статья 59» showed through the card and its buttons in the BROW-073 run's shot). The bot's side: its turn's progress
post ends («done», `props.relay_progress`, as Hermes' plugin sets it) and its answer follows."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _pixels import pixels  # noqa: E402
from _sheet_common import AGENT_BAR, watch_agent_page_scrolled  # noqa: E402

META = {
    "id": "browser/agent-done-card-opaque",
    "title": "The agent's finished-task card over its page is opaque from the moment it shows",
    "spec": "docs/relay-browser-v2.md",
    "flows": ["BROW-074"],
    "bugs": ["BROW-074"],
    "tags": ["browser", "agent"],
    "run_on": {"size": ["large", "small"]},
}


def card_band(q):
    """The card's upper right, between its grabber and the answer line, right of the title and subtitle: only the
    card's own background may be there (r13: the page's paragraph showed through exactly there; the band beside the
    answer line happened to be over the page's blank gap)."""
    bar = q.see(id=AGENT_BAR, timeout=4)
    message = q.find(id="relay-agent-browser-message")
    bottom = message[0].y - 2.0 if message else bar.y + bar.h * 0.45
    return bar.x + bar.w * 0.70, bar.x + bar.w * 0.95, bar.y + 22.0, bottom


def check_opaque(q, when):
    x0, x1, y0, y1 = card_band(q)
    px = pixels(q)
    lumas = []
    y = y0
    while y < y1:
        x = x0
        while x < x1:
            lumas.append(px.luma(x, y))
            x += 2.0
        y += 2.0
    darkest = min(lumas) if lumas else 1.0
    brightest = max(lumas) if lumas else 0.0
    state = q.setup("agent-browser", do="state").get("extra") or {}
    q.log("card band %s (%.0f..%.0f x %.0f..%.0f): luma %.3f … %.3f over %d samples; bar %s; web view %s" % (
        when, x0, x1, y0, y1, darkest, brightest, len(lumas), state.get("barLayer"), state.get("webViewFrame")))
    # One flat colour (the card's): page text behind a see-through card makes darker strokes in a light card.
    # The card's band is one flat colour; r14 measured 0.980 … 0.996 with the page's paragraph faintly through a 0.98
    # background (BROW-074), so even a 2 % ghost fails.
    q.check(brightest - darkest < 0.008, "the card is opaque %s: no page text through it (luma %.3f … %.3f)" % (when, darkest, brightest))


def run(q):
    watch_agent_page_scrolled(q)
    q.step("The bot's turn ends: its progress post says done, its answer follows (the bot's side)")
    now = int(time.time() * 1000)
    progress = {"v": 1, "id": "qa-done-%d" % now, "seg": 1, "state": "done", "lang": "ru", "started": now - 53000,
                "finished": now, "steps": [{"icon": "🌐", "text": "Открываю страницу", "t": 1.0},
                                           {"icon": "📜", "text": "Листаю страницу", "t": 20.0}]}
    q.seed("bot_post", message="✓ Готово", props={"relay_progress": progress})
    time.sleep(0.5)
    q.seed("bot_post", message="59")
    q.see(("В чат", "To chat"), timeout=20)
    check_opaque(q, "as it appears")
    time.sleep(1.5)
    check_opaque(q, "settled")
    q.shot("done-card")
    q.tap_text(("Закрыть", "Close"), exact=True)
