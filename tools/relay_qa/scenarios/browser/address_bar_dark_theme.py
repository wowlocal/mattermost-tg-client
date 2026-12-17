"""The address bar over the start page takes the theme's colours with the keyboard up (rc-2, owner's screenshot).

In Telegram's dark theme (iOS itself light) the bar riding on the keyboard had a white panel behind it and a light-grey
field, while the suggestions, the keyboard and ✕ were dark: the start page's blank web view (about:blank, white
whatever the theme) showed through the bar, and the field's glass turned light over it. After a switch to night mode
with the bar open the suggestions list stayed white with white text (BROW-065). The list, the bar's panel and field
are sampled on the screenshot (the tree has no colours) beside the field and inside it, in the light theme, after a
switch to night mode while the bar is open, and when the bar is opened again in night mode.

The colours can only be seen with the software keyboard up (the bar rides on it only then; a simulator's hardware
keyboard must be disconnected, I/O ▸ Keyboard ▸ Connect Hardware Keyboard off). With the hardware keyboard the bar
stays at the bottom over the theme's background, so the scenario checks the cause instead, in the tree: the blank
page's web view must not be on screen under the start page.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, open_browser  # noqa: E402
from _pixels import pixels  # noqa: E402

META = {
    "id": "browser/address-bar-dark-theme",
    "title": "The address bar on the keyboard in the theme's colours",
    "spec": "docs/relay-browser-v2.md",
    "flows": ["N9"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-062", "BROW-065"],
    "surfaces": ["relay-browser-address"],
    "run_on": {"device": ["ac-1", "rc2", "rc3-full"]},
}


def night(q, on):
    """Telegram's night mode (not iOS's appearance) through the agent-control command, as the owner's theme was set."""
    q.seed("ui", action="ui_settings_set", args={"id": "appearance.auto_night", "value": "off"}, timeout=25)
    q.seed("ui", action="ui_settings_set", args={"id": "appearance.night_mode", "value": bool(on)}, timeout=25)
    time.sleep(6.0)  # the «Night Mode → On» toast goes away before the bar is sampled


def sample(q, state, dark):
    field = q.see(id="relay-browser-address-field", timeout=6)
    typing = q.see(id="relay-browser-start-typing", timeout=6)
    q.shot(state)
    # The cause, which the tree shows with either keyboard: the blank page's web view on screen under the typing list.
    # A page-sized scroll view lists two tall indicators; the typing list has two, the web view under it two more
    # (same frame with the hardware keyboard, the whole page with the software one). With it hidden nothing white is
    # left to show through the bar.
    tall = [e for e in q.screen() if e.type == "Slider" and e.h > 300 and e.y >= typing.y - 1]
    q.check(len(tall) <= 2, "%s: the blank page's web view is on screen under the typing list (%d page-sized scroll "
            "indicators: %r)" % (state, len(tall), [(e.y, e.h) for e in tall]))
    # The suggestions list's own background, below its rows (rc-2: after a switch to night mode with it open it
    # stayed white while its text turned white). Seen with either keyboard.
    list_y = typing.y + typing.h - 12
    keyboard = q.find(id="inputView")
    px = pixels(q, upto_pt=max(list_y, keyboard[0].y if keyboard else 0))
    listed = px.luma(q.screen_w / 2, list_y)
    q.log("LUMA %s list %.2f" % (state, listed))
    if dark:
        q.check(listed < 0.25, "%s: the suggestions list is light (luma %.2f) in the dark theme" % (state, listed))
    else:
        q.check(listed > 0.75, "%s: the suggestions list is dark (luma %.2f) in the light theme" % (state, listed))
    if not keyboard:
        q.log("%s: no software keyboard (hardware keyboard connected): the bar is at the bottom, its colours not "
              "sampled" % state)
        return
    kb = keyboard[0]
    cy = field.cy
    panel = {
        "left of the field": px.luma(6, cy),
        "right of ✕": px.luma(q.screen_w - 6, cy),
        "under the field": px.luma(q.screen_w / 2, kb.y - 3),
    }
    inside = px.luma(field.x + field.w - 30, cy)
    q.log("LUMA %s panel %s field %.2f" % (state, {k: round(v, 2) for k, v in panel.items()}, inside))
    for where, value in panel.items():
        if dark:
            q.check(value < 0.25, "%s: the bar's panel %s is light (luma %.2f) in the dark theme" % (state, where, value))
        else:
            q.check(value > 0.75, "%s: the bar's panel %s is dark (luma %.2f) in the light theme" % (state, where, value))
    if dark:
        q.check(inside < 0.35, "%s: the address field is light (luma %.2f) in the dark theme" % (state, inside))
    else:
        q.check(inside > 0.6, "%s: the address field is dark (luma %.2f) in the light theme" % (state, inside))


def run(q):
    try:
        night(q, False)
        q.flow_begin("N9", "light theme: focus the bar over the start page")
        open_browser(q)
        bar(q, "relay-browser-address", "Address", "Адрес")
        q.see(id="relay-browser-start-typing", timeout=6)
        sample(q, "bar-light", dark=False)

        q.flow_begin("N9", "night mode turned on while the bar is open")
        night(q, True)
        sample(q, "bar-dark-switched", dark=True)

        q.flow_begin("N9", "dark theme: close the bar and open it again (the owner's screenshot)")
        q.tap(id="relay-browser-address-cancel")
        q.see(id="relay-browser-start-page", timeout=6)
        bar(q, "relay-browser-address", "Address", "Адрес")
        q.see(id="relay-browser-start-typing", timeout=6)
        sample(q, "bar-dark", dark=True)
        q.tap(id="relay-browser-address-cancel")
        q.see(id="relay-browser-start-page", timeout=6)
    finally:
        night(q, False)
