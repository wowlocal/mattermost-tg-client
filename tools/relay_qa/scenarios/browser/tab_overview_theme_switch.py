"""rc-3 re-check QA (7619020b67): the tab overview keeps the theme it was first shown in. Open the browser and its
overview (⧉) in the day theme, close it with «Готово», switch Telegram to night mode while the browser stays open (the
agent's setting, as auto-night at sunset would), and open ⧉ again: the overview is still light grey while its text has
turned white: «ВАШИ · 2», «2 вкладки» and the status bar's clock are white on light grey (unreadable), «+» is faint, and
the cards' title bars are dark. The other way round (night → day) the overview is black with the day theme's dark
text. Closing the browser and opening it again fixes it. The start page and the bar follow the switch (BROW-065).

Flow: day theme → Apps → Browser → a page → ⧉ → «Готово» → night mode on → ⧉ → still true: the overview's
background is dark (as when the browser is opened in night mode); then day again → ⧉ → light.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402
from _pixels import pixels  # noqa: E402

META = {
    "id": "browser/tab-overview-theme-switch",
    "title": "The tab overview follows a theme switch made while the browser is open",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["N9"],
    "tags": ["browser", "regression", "ipad"],
    "bugs": ["BROW-078"],
    "surfaces": ["relay-tab-overview"],
    "run_on": {"device": ["rc3-full", "rc2", "ac-1", "rc3-full-ipad"]},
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
    time.sleep(6.0)  # the toast goes away before the overview is opened


def overview_luma(q, state):
    """Open ⧉ and sample the overview's own background: below the cards, left of the otter, above the bottom row."""
    q.tap(id="relay-browser-tabs")
    q.see(id="relay-tab-overview-done", timeout=8)
    time.sleep(1.5)  # the overview's appear animation
    q.shot(state)
    px = pixels(q)
    samples = [px.luma(q.screen_w * 0.25, q.screen_h * 0.6), px.luma(q.screen_w * 0.5, q.screen_h * 0.12)]
    q.log("LUMA %s overview background %s" % (state, [round(v, 2) for v in samples]))
    return max(samples), min(samples)


def run(q):
    theme(q, None)
    try:
        q.flow_begin("N9", "theme switched while the browser is open, then ⧉")
        open_browser(q)
        go(q, "dns.html", "RTX 5070")
        hi, lo = overview_luma(q, "overview-day")
        q.check(lo > 0.75, "the overview in the day theme is light (luma %.2f)" % lo)
        q.tap(id="relay-tab-overview-done")
        q.step("Night mode on while the browser stays open")
        theme(q, True)
        hi, lo = overview_luma(q, "overview-after-switch-to-night")
        q.check(hi < 0.25, "after a switch to night mode with the browser open the overview is still light "
                "(luma %.2f): its white text is unreadable on it" % hi)
        q.tap(id="relay-tab-overview-done")
        q.step("Day again while the browser stays open")
        theme(q, None)
        hi, lo = overview_luma(q, "overview-after-switch-to-day")
        q.check(lo > 0.75, "after a switch back to the day theme with the browser open the overview is dark "
                "(luma %.2f): its dark text is unreadable on it" % lo)
        q.tap(id="relay-tab-overview-done")
    finally:
        theme(q, None)
