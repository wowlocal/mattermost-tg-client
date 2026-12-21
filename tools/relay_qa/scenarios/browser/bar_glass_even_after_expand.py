"""rc-3 UX review r4 (d8f0d3a1f7, BROW-081): after the bottom bar re-expands from collapsed, its address capsule blurs
the page only from about a fifth of its width on; in its first part (the reading progress' fill) the page text runs
sharp through the glass up to a hard vertical edge. Telegram's glass is even: the whole capsule blurs what is under it,
as before the page was scrolled.

Flow: the long page → scroll so the bar collapses (the reading progress grows) → tap the collapsed capsule → still
true: the glass in the capsule's read part is as smooth as in its unread part (no sharp page text in either).

The measure: the mean horizontal luma gradient (×1000) in a band of the capsule. Sharp text behind measured 16.8 in the
read part on d8f0d3a1f7 (bar-back of 20261221-041802-gate-coverage), the blurred part ~1.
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


def gradient(px, x0, x1, y0, y1):
    step = 1.0 / px.scale
    total, n, y = 0.0, 0, y0
    while y < y1:
        x = x0
        while x < x1:
            total += abs(px.luma(x, y) - px.luma(x + step, y))
            n += 1
            x += step
        y += step
    return total / max(1, n) * 1000.0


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
    y0, y1 = addr.y + 4.0, addr.y + addr.h - 4.0
    # The capsule's read part (its start: the reading progress fills from the left) and its unread end, clear of the
    # rounded ends and of the centred host.
    read = gradient(px, left + 4.0, left + 16.0, y0, y1)
    unread = gradient(px, right - 40.0, right - 24.0, y0, y1)
    q.log("capsule %.0f..%.0f: gradient read part %.1f, unread part %.1f" % (left, right, read, unread))
    q.check(read <= max(5.0, unread * 3.0), "the capsule's read part is blurred like the rest (gradient %.1f vs %.1f)" % (read, unread))
