"""rc-3 UX review r3 (57091daa71, BROW-075, polish): at the bottom bar's leading end ⌄ (Свернуть) and ‹ (Назад) were two
identical 44 pt glass chevron circles 8 pt apart, so the pair read as a back/forward pair (on the start page ‹ is greyed:
«a disabled/enabled pair»). Telegram keeps its minimize arrow apart from navigation (FullscreenControlsComponent: ⌄
alone at the leading end).

Flow: Apps → Browser → a page → still true: ⌄ stands apart from ‹ (a gap clearly wider than the 8 pt between ‹ and the
address or between ⧉ and ⋯), and both still work: ‹ goes back, ⌄ minimizes.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402

META = {
    "id": "browser/bar-minimize-apart",
    "title": "⌄ stands apart from ‹ at the bar's leading end",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-075"],
    "surfaces": ["relay-browser-"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar
}


def run(q):
    open_browser(q)
    go(q, "dns.html", "RTX 5070")
    go(q, "long.html", "Статья")
    minimize = q.see(id="relay-browser-minimize", timeout=6)
    back = q.see(id="relay-browser-back", timeout=6)
    tabs = q.see(id="relay-browser-tabs", timeout=6)
    more = q.see(id="relay-browser-menu", timeout=6)
    gap = back.x - (minimize.x + minimize.w)
    pair = more.x - (tabs.x + tabs.w)
    q.log("⌄ %.0f..%.0f, ‹ %.0f..%.0f: gap %.0f pt; ⧉ to ⋯ %.0f pt" % (minimize.x, minimize.x + minimize.w, back.x, back.x + back.w, gap, pair))
    q.shot("bar-leading-end")
    q.check(gap >= pair + 8.0, "⌄ stands apart from ‹ (gap %.0f pt, the bar's buttons are %.0f pt apart)" % (gap, pair))
    q.step("‹ still goes back")
    q.tap(id="relay-browser-back")
    q.see("RTX 5070", ocr="only", timeout=8)
    q.step("⌄ still minimizes the browser")
    q.tap(id="relay-browser-minimize")
    time.sleep(1.0)
    q.not_see(id="relay-browser-back", timeout=4)
