"""rc-3 re-check QA (7619020b67, BROW-080): under the browser's bottom bar (⌄ ‹ address ⧉ ⋯) the last ~14 pt of the
screen, the home indicator's strip, take the theme's colour, not the page's. Night theme over a light page: a light
band behind the bar with a black strip under it. Day theme over a dark page: a white strip under a dark band. The bar is
glass over the page; the strip should be the page's colour, as the band above it is.

Flow: night theme → Apps → Browser → a light page (the dns fixture) → still true: the strip at the screen's bottom edge
is light, as the page; day theme → a dark page (the github fixture) → the strip is dark.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402
from _pixels import pixels  # noqa: E402

META = {
    "id": "browser/bar-home-strip-page-colour",
    "title": "The strip under the browser bar has the page's colour, not the theme's",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["N9"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-080"],
    "surfaces": ["relay-browser-address"],
    "run_on": {"device": ["rc3-full", "rc2", "ac-1"]},
}


def theme(q, night):
    """Telegram's night mode through the agent-control command (SEED), as bar-dark-theme-light-page does."""
    if night is None:
        q.seed("ui", action="ui_settings_set", args={"id": "appearance.night_mode", "value": False}, timeout=25)
        q.seed("ui", action="ui_settings_set", args={"id": "appearance.auto_night", "value": "system"}, timeout=25)
        time.sleep(6.0)
        return
    q.seed("ui", action="ui_settings_set", args={"id": "appearance.auto_night", "value": "off"}, timeout=25)
    q.seed("ui", action="ui_settings_set", args={"id": "appearance.night_mode", "value": bool(night)}, timeout=25)
    time.sleep(6.0)  # the toast goes before the strip is sampled


def strip(q, state):
    """The strip's colour at the screen's bottom edge, left and right of the home indicator, and the band's colour at
    the bar's top edge (beside ⌄, the leftmost button)."""
    field = q.see(id="relay-browser-address", timeout=6)
    time.sleep(1.5)
    q.shot(state)
    px = pixels(q)
    edge = [px.luma(q.screen_w * 0.12, q.screen_h - 3), px.luma(q.screen_w * 0.88, q.screen_h - 3)]
    band = px.luma(4, field.y - 6)
    q.log("LUMA %s strip %s band %.2f" % (state, [round(v, 2) for v in edge], band))
    return edge, band


def run(q):
    theme(q, True)
    try:
        q.flow_begin("N9", "night theme over a light page, then day over a dark page: the strip under the bar")
        open_browser(q)
        go(q, "dns.html", "RTX 5070")
        time.sleep(2.0)
        edge, band = strip(q, "night-light-page-strip")
        q.check(min(edge) > 0.6, "night theme over a light page: the strip under the bar is dark (luma %s), the "
                "theme's colour, under the page's light band (%.2f)" % ([round(v, 2) for v in edge], band))
        q.step("Day theme, a dark page")
        theme(q, None)
        go(q, "github.html", "github")
        time.sleep(2.0)
        edge, band = strip(q, "day-dark-page-strip")
        q.check(max(edge) < 0.4, "day theme over a dark page: the strip under the bar is light (luma %s), the "
                "theme's colour, under the page's dark band (%.2f)" % ([round(v, 2) for v in edge], band))
    finally:
        theme(q, None)
