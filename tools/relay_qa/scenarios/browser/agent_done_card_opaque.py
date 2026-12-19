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
    "tags": ["browser", "agent"],
    "run_on": {"size": ["large", "small"]},
}


def card_band(q):
    """The card's empty band right of the answer line: only the card's own background may be there."""
    bar = q.see(id=AGENT_BAR, timeout=4)
    message = q.find(id="relay-agent-browser-message")
    top = message[0].y if message else bar.y + bar.h * 0.45
    h = message[0].h if message else 20.0
    return bar.x + bar.w * 0.45, bar.x + bar.w * 0.92, top, top + h


def check_opaque(q, when):
    x0, x1, y0, y1 = card_band(q)
    px = pixels(q)
    lumas = []
    y = y0 + 2.0
    while y < y1 - 2.0:
        x = x0
        while x < x1:
            lumas.append(px.luma(x, y))
            x += 3.0
        y += 3.0
    darkest = min(lumas) if lumas else 1.0
    brightest = max(lumas) if lumas else 0.0
    q.log("card band %s: luma %.3f … %.3f over %d samples" % (when, darkest, brightest, len(lumas)))
    # One flat colour (the card's): page text behind a see-through card makes darker strokes in a light card.
    q.check(brightest - darkest < 0.04, "the card is opaque %s: no page text through it (luma %.3f … %.3f)" % (when, darkest, brightest))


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
