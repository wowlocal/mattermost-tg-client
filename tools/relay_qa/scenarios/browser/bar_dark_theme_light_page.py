"""rc-3 QA (final QA of 57091daa71): in Telegram's night theme, over an ordinary light web page, the browser's bottom
bar (⌄ ‹ [address] ⧉ ⋯) turns flat mid-grey with white glyphs: «127.0.0.1» white on grey (luma ~0.72, contrast ~2:1)
reads as disabled, on a light band with a black strip under it. Over a dark page (the start page) the same bar is
right (dark glass), and in the day theme over the same page it is right (light glass, dark glyphs). Most sites are
light, so this is the bar a person in night mode sees nearly all the time.

Flow: night theme → Apps → Browser → a light page (the dns fixture) → still true: the address capsule is either dark
glass (as over the start page) or light glass (as in the day theme), never a mid-grey fill.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402
from _pixels import pixels  # noqa: E402

META = {
    "id": "browser/bar-dark-theme-light-page",
    "title": "Night theme: the browser's bottom bar over a light page is not a disabled-looking mid-grey",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["N9"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-077"],
    "surfaces": ["relay-browser-address"],
    "run_on": {"device": ["rc3-full", "rc2", "ac-1"]},
}


def theme(q, night):
    """Telegram's night mode through the agent-control command (SEED), as address-bar-dark-theme does."""
    if night is None:
        # Day first (the night mode is refused once auto-night is «system»), else the lane stays in night colours
        # after the run while iOS is light.
        q.seed("ui", action="ui_settings_set", args={"id": "appearance.night_mode", "value": False}, timeout=25)
        q.seed("ui", action="ui_settings_set", args={"id": "appearance.auto_night", "value": "system"}, timeout=25)
        return
    q.seed("ui", action="ui_settings_set", args={"id": "appearance.auto_night", "value": "off"}, timeout=25)
    q.seed("ui", action="ui_settings_set", args={"id": "appearance.night_mode", "value": bool(night)}, timeout=25)
    time.sleep(6.0)  # the toast goes before the bar is sampled


def run(q):
    theme(q, True)
    try:
        q.flow_begin("N9", "night theme, a light web page in the person's browser")
        open_browser(q)
        go(q, "dns.html", "RTX 5070")
        time.sleep(2.0)
        field = q.see(id="relay-browser-address", timeout=6)
        q.shot("night-light-page")
        px = pixels(q)
        # Inside the capsule, left of its text (the text is centred).
        fill = px.luma(field.x + 14, field.cy)
        q.log("LUMA capsule fill %.2f at %.0f,%.0f" % (fill, field.x + 14, field.cy))
        q.check(fill < 0.4 or fill > 0.85, "the address capsule over a light page in the night theme is a mid-grey fill "
                "(luma %.2f): white text on it reads as disabled" % fill)
    finally:
        theme(q, None)
