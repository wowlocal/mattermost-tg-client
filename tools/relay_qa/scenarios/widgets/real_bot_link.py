"""Real model (the dev bot agent-browser on Hermes profile relaybrowser, plugin 0.32.0): the person asks for a link card
in words; the bot makes a card whose link opens in Relay's browser (it did not set open, the default), and when the
person asks for Safari it sets open: external. The person's side is real typing and taps; nothing is seeded."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "chat"))
from _chat_common import focus_composer  # noqa: E402
from _links_common import dismiss_open_prompt, back_to_relay, CONFIRM, PAGE, close_browser, frontmost_is_relay, last_link, open_bot_dm  # noqa: E402

META = {
    "id": "widgets/real-bot-link",
    "title": "Real model: the bot's link card opens in Relay's browser; asked for Safari, it opts out",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["LINK-F1", "LINK-F2"],
    "tags": ["widgets", "campaign"],
    "run_on": {"person": ["carol", "bob", "dave"]},  # same dev bot allow-list as chat/slash-confirm-buttons
    "bugs": [],
}


def ask(q, text):
    focus_composer(q)
    q.paste(text)
    q.tap(("Send", "Отправить"), exact=True)


def open_card_link(q, before=0, timeout=150):
    """The bot's newest card with a link (more «example.com» lines on screen than `before`): tap its button, the
    lowest such line."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if len(q.find("example.com", ocr="only")) > before:
            break
        time.sleep(5)
    time.sleep(3)  # the card finishes drawing
    q.shot("bot-card")
    # The card's button: a line that is not the caption, near the bottom of the newest bubble; the model picks its
    # label, so take the lowest OCR line on a widget that mentions example.com or a usual verb.
    # The button: a short line that starts with a verb (the bot's own text reply that quotes the label is longer, or
    # has quotes); the lowest one is the newest card's.
    verbs = ("Открыть", "Open", "Перейти", "Go to", "Сайт", "Website")
    hits = [e for e in q.find(verbs, ocr="only") if e.cy < q.screen_h - 120 and len(e.label) <= 28
            and e.label.strip().startswith(verbs) and "«" not in e.label]
    q.check(bool(hits), "the bot's card has a link button")
    hit = max(hits, key=lambda e: e.cy)
    q.tap_xy(hit.cx, hit.cy, "the card's link button «%s»" % hit.label)
    q.check(not q.find(CONFIRM, ocr="only"), "no question before the link")


def run(q):
    dismiss_open_prompt(q)
    open_bot_dm(q)
    q.flow_begin("LINK-F1", "ask for a link card; tap its link: Relay's browser")
    before = len(q.find("example.com", ocr="only"))
    ask(q, "Сделай мне карточку со ссылкой на https://example.com/ (кнопкой), без лишних слов.")
    open_card_link(q, before=before + 1)  # the person's own message shows the address once
    q.see(id="relay-browser-address", timeout=15)
    q.see(PAGE, ocr="only", timeout=20)
    q.check(frontmost_is_relay(q), "Relay stays in front")
    q.shot("real-in-app")
    first = last_link(q)
    q.check(first.get("opened") == "in_app", "the bot left open out, so Relay's browser: %s" % first)
    close_browser(q)
    q.flow_begin("LINK-F2", "ask for the same link to open in Safari")
    before = len(q.find("example.com", ocr="only"))
    ask(q, "Сделай ещё одну такую карточку, но чтобы ссылка открывалась в Safari, а не внутри.")
    open_card_link(q, before=before)
    time.sleep(4.0)
    q.check(not frontmost_is_relay(q), "the bot set open: external, so the system browser took it")
    q.shot("real-external")
    back_to_relay(q)
    second = last_link(q)
    q.check(second.get("opened") == "external", "Relay handed it to the system browser: %s" % second)
