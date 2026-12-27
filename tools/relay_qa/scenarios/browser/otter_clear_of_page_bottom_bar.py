"""rc-3 QA (final QA of 57091daa71): in the person's own browser the otter at its rc-3 default corner (bottom right,
above Relay's bar) lies on a web page's own bottom bar. On a shop page (the dns fixture: «Корзина 0 ₽ · Перейти к
оформлению») it covers the right half of the page's main button, «Перейти к оф…» is all that shows. The otter keeps
clear of the browser's own controls (browser/otter-clear-of-browser-bars), not of what the page pins to its bottom,
which on phones is where shops, maps and forms put their primary action.

Flow: Apps → Browser → the dns fixture → still true: the page's «Перейти к оформлению» is fully visible (not under
the otter).
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402

META = {
    "id": "browser/otter-clear-of-page-bottom-bar",
    "title": "The otter at its default corner does not cover a page's own bottom bar in the browser",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F1"],
    "tags": ["browser", "otter", "regression"],
    "bugs": ["OTTE-017"],
    "surfaces": ["relay-browser-"],
    "run_on": {"size": ["large", "small"]},
}

OTTER = "relay-otter"
CHECKOUT = "Перейти к оформлению"        # the fixture page is Russian in both languages


def run(q):
    q.setup("otter", do="reset")          # the rc-3 default: bottom right, untucked, on
    time.sleep(0.8)
    q.flow_begin("OTTER-F1", "a shop page in the person's browser with the otter at its default corner")
    open_browser(q)
    go(q, "dns.html", "RTX 5070")
    time.sleep(1.5)
    q.shot("dns-page")
    otter = q.see(id=OTTER, timeout=6)
    q.log("otter at %.0f,%.0f %.0fx%.0f" % (otter.x, otter.y, otter.w, otter.h))
    # Still true: the page's primary action reads in full; OCR reads only what is visible, so the otter's cover cuts it.
    q.see(CHECKOUT, ocr="only", timeout=6)
    q.setup("otter", do="reset")
