"""Regression HUB-025: with a Relay passcode set and Hub cards present, the hint's unseen dot sits clear after the
chat list's title, as it does without a passcode. The title is drawn by the stories row there, moved right of the
centre to make room for the padlock; rc-2's hint was laid out against a centred estimate of the title, so its dot was
drawn on the last letter of «Чаты»."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "browser"))
from _hub_common import post, start  # noqa: E402
from _hub_common import fold_band  # noqa: E402
from _pixels import pixels  # noqa: E402
from title_locks_with_passcode import CODE, open_passcode_settings, passcode_off  # noqa: E402

META = {
    "id": "hub/hint-dot-clear-of-padlock",
    "title": "Passcode set: the Hub hint's dot sits after the title, not on its last letter",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F1"],
    "tags": ["hub", "regression"],
    "bugs": ["HUB-025"],
    "surfaces": ["relay-hub-hint"],
    "run_on": {"size": ["large", "small", "default"]},
}


def title_row(q):
    """The chat list's title as read off the screen (the top bar's «Чаты»)."""
    found = [t for t in q.find(q.L("Chats", "Чаты"), ocr="only") if t.cy < 140]
    q.check(bool(found), "the chat list's title is on screen")
    return found[0]


def dot_and_text(q, title):
    """In the title's row: the leftmost blue pixel (the unseen dot, Telegram's accent colour) and the rightmost dark one
    (the title's last letter; the padlock is left of the text), in points."""
    p = pixels(q, upto_pt=title.y + title.h + 10)
    x0, x1 = int((title.x - 40) * p.scale), int((title.x + title.w + 40) * p.scale)
    # The text's own band (the hint's label, when a widget needs the person, is blue too and sits under it).
    y0, y1 = int((title.y + 1) * p.scale), int((title.y + title.h - 1) * p.scale)
    blue_min, dark_max = None, None
    for y in range(max(0, y0), min(len(p.rows), y1)):
        row = p.rows[y]
        for x in range(max(0, x0), min(p.w, x1)):
            i = x * p.bpp
            r, g, b = row[i], row[i + 1], row[i + 2]
            if b > 200 and r < 110 and 60 < g < 190:
                blue_min = x if blue_min is None else min(blue_min, x)
            elif r < 90 and g < 90 and b < 90:
                dark_max = x if dark_max is None else max(dark_max, x)
    s = p.scale
    return (None if blue_min is None else blue_min / s), (None if dark_max is None else dark_max / s)


def check_dot(q, what):
    title = title_row(q)
    dot, text_end = dot_and_text(q, title)
    q.log("%s: title «%s» at %.0f..%.0f, last dark pixel %s, dot from %s" % (
        what, title.label, title.x, title.x + title.w, text_end, dot))
    q.check(dot is not None, "%s: the hint's unseen dot is drawn" % what)
    q.check(text_end is not None, "%s: the title's text is found" % what)
    q.check(dot >= text_end + 1.0, "%s: the dot (from x=%.1f) sits clear after the title's last letter (x=%.1f)" % (
        what, dot, text_end))


def news(q, slug, value):
    """The band folded away (a band on screen is the Hub seen), then the bot changes a card: the hint's dot says so."""
    if q.wait_for(id="relay-hub-card-*", timeout=1.5):
        fold_band(q)
    q.step("The bot posts or changes a card: the hint's dot says so")
    post(q, slug, value)
    q.seed("wait", seconds=4.0)
    time.sleep(1.5)


def run(q):
    start(q, "qa-a")
    q.launch()
    q.tap_text(q.L("Chats", "Чаты"), exact=True)
    q.see(id="relay-hub-hint", timeout=10)
    q.flow_begin("HUB-F1", "the hint's dot beside the title, without and with a passcode")
    news(q, "qa-b", None)
    check_dot(q, "no passcode")
    q.shot("dot-no-passcode")
    try:
        q.step("Turn on a passcode in Settings")
        open_passcode_settings(q)
        q.tap_text(q.L("Turn Passcode On", "Включить код-пароль"))
        time.sleep(1.0)
        q.type(CODE, focus_wait=1.0)
        time.sleep(1.0)
        q.type(CODE, focus_wait=0.5)
        q.see(q.L("Turn Passcode Off", "Отключить код-пароль"), ocr="only", timeout=8)
        q.back()
        q.back()
        q.tap_text(q.L("Chats", "Чаты"), exact=True)
        time.sleep(1.0)
        news(q, "qa-a", "QA-A2")
        q.shot("dot-with-padlock")
        check_dot(q, "passcode set")
    finally:
        try:
            passcode_off(q)
        except Exception:  # noqa: BLE001 - the original failure is what matters
            pass
    q.tap_text(q.L("Chats", "Чаты"), exact=True)
    q.see(id="relay-hub-hint", timeout=10)
