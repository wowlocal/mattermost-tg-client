"""rc-3 UX review r4 (d8f0d3a1f7, BROW-081): after the bottom bar re-expands from collapsed, the address capsule is
two things: from its start up to a hard vertical edge (~18 pt in) a flat grey patch, then glass with the page faintly
behind it (the review read it as «sharp on the left, blurred on the right»). Telegram's glass is even, as before the
page was scrolled.

Flow: the long page → scroll so the bar collapses (the reading progress grows) → tap the collapsed capsule → still
true: the capsule's read part looks like its unread part (no grey patch with a hard edge).

Root cause (rc-4, lldb on the lane): the «edge» was Telegram's reading-progress fill (7 % of the text colour from the
capsule's start). In Relay's bottom bar the page shows faintly through the glass capsule; the fill masked it up to a hard
edge, so the capsule read as half glass, half grey patch. With the fill hidden in the live app the capsule was even.

The measure: the mean luma of the read part against the unread part at the capsule's middle rows (d8f0d3a1f7: 227 vs
248 by day).
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402
from _pixels import pixels  # noqa: E402

META = {
    "id": "browser/bar-glass-even-after-expand",
    "title": "After the bar re-expands, the whole address capsule blurs the page (no sharp read part)",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-081"],
    "surfaces": ["relay-browser-show-bar"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar
}

CAPSULE_INSET = 14.0      # the address view draws its capsule 14 pt inside its frame


def mean_luma(px, x0, x1, y0, y1):
    step = 1.0 / px.scale
    total, n, y = 0.0, 0, y0
    while y < y1:
        x = x0
        while x < x1:
            total += px.luma(x, y)
            n += 1
            x += step
        y += step
    return total / max(1, n) * 255.0


def run(q):
    open_browser(q)
    go(q, "long.html", "Статья")
    q.step("Scroll the page so the bar collapses and the reading progress grows")
    q.swipe("up", at=(0.5, 0.6), distance=0.4, settle=1.5)
    q.see(id="relay-browser-show-bar", timeout=4)
    q.step("Tap the collapsed capsule")
    q.tap(id="relay-browser-show-bar")
    time.sleep(1.5)
    addr = q.see(id="relay-browser-address", timeout=4)
    q.check(addr.h >= 40, "the full bar is back (address %.0f pt high)" % addr.h)
    q.shot("bar-back-glass")
    px = pixels(q)
    left = addr.x + CAPSULE_INSET
    right = addr.x + addr.w - CAPSULE_INSET
    cy = addr.y + addr.h / 2.0
    # The capsule's start (the reading progress fills from the left, ~18 pt after this scroll) and its unread end, clear
    # of the rounded ends' rims and of the centred host.
    read = mean_luma(px, left + 6.0, left + 14.0, cy - 6.0, cy + 6.0)
    unread = mean_luma(px, right - 40.0, right - 24.0, cy - 6.0, cy + 6.0)
    q.log("capsule %.0f..%.0f: luma read part %.1f, unread part %.1f" % (left, right, read, unread))
    q.check(abs(read - unread) <= 8.0, "the capsule's read part looks like the rest (luma %.1f vs %.1f)" % (read, unread))
