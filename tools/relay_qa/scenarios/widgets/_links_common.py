"""Widget links (docs/relay-inline-widgets.md §9): a link a bot puts in a widget opens in Relay's in-app browser unless
the bot opts out with open: external | app. The bot's side is SEED (the dev bot agent-browser, Hermes profile
relaybrowser: `widget_template` renders the card with this checkout's plugin, `hub_post` posts a Hub card); the
person's side is real taps. Files starting with _ are not scenarios."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "chat"))
from _chat_common import open_bot_dm  # noqa: E402,F401

URL = "https://example.com/"
PAGE = ("This domain is for use", "Данный домен", "Example Domain")
CONFIRM = ("Open this link?", "Открыть эту ссылку?")
OPEN = ("Open", "Открыть")


def tag():
    return "QA%d" % (int(time.time()) % 100000)


def post_details(q, label, open_mode=None, url=URL):
    """The bot posts a `details` card with a link button (SEED); returns the card's title."""
    title = "Links %s" % tag()
    link = {"label": label, "url": url}
    if open_mode:
        link["open"] = open_mode
    data = {"title": title, "rows": [{"label": "Site", "value": "example.com"}], "link": link}
    q.seed("widget_template", name="details", data=data, caption="The example.com page is one tap away.")
    return title


def tap_link(q, label):
    """The person taps the card's link button and confirms Relay's «Open this link?» (sdk-v1 §5.2)."""
    q.step("Tap the card's «%s» button" % label)
    q.tap(label, ocr="only", index=-1, timeout=20)
    q.see(CONFIRM, ocr="only", timeout=8)
    q.shot("confirm")
    q.check(not q.find("relay-open", ocr="only"), "the confirmation shows the address without the open marker")
    q.step("Tap Open")
    q.tap_text(OPEN, exact=True, timeout=6)  # Telegram's alert: not in the accessibility tree, by its text


def last_link(q):
    """What Relay opened last and how (the debug remote's tgwidget state; Relay must be in front)."""
    result = q.setup("tgwidget", do="state")
    extra = result.get("extra") if isinstance(result.get("extra"), dict) else result
    return (extra or {}).get("last_link") or {}


def frontmost_is_relay(q):
    app = next((e for e in q.screen() if e.type == "Application"), None)
    return bool(app and "relay" in (app.label or "").lower())


def close_browser(q):
    """Cleanup: fold the browser away (⌄), as a person does on a phone; the tab stays in the browser."""
    q.step("Fold the browser away")
    if q.find(id="relay-browser-close"):
        q.tap(id="relay-browser-close")
    elif q.find(id="relay-browser-minimize"):
        q.tap(id="relay-browser-minimize")
    else:
        q.back()
    time.sleep(1.5)


def back_to_relay(q):
    """Back to the running Relay without relaunching it (relay://home with no card opens Relay as it was), so its
    in-memory state (the last link) is still there."""
    q.open_url("relay://home", settle=3.0)
    dismiss_open_prompt(q)


def dismiss_open_prompt(q):
    """iOS asks «Open in “Relay”?» when relay:// is opened over another app (Safari): its Open button, the line that
    reads exactly «Открыть» / «Open» (the title starts with the same word)."""
    if not q.find(("Открыть в приложении", "Open in"), ocr="only"):
        return
    buttons = [e for e in q.find(OPEN, ocr="only") if e.label.strip() in OPEN]
    if buttons:
        b = max(buttons, key=lambda e: e.cy)
        q.tap_xy(b.cx, b.cy, "iOS's «Open in Relay?» Open")
        time.sleep(2.0)
