"""The browser's ‹ and › between two pages, ✕ closing it (iPad: Telegram's top bar; rc-1 coverage: relay-browser-forward, relay-browser-close had never been touched by a scenario).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, go, open_browser  # noqa: E402

META = {
    "run_on": {"size": ["ipad"]},
    "id": "browser/back-forward-close",
    "title": "iPad: ‹ and › between two pages, ✕ closes the browser",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["N5"],
    "tags": ["browser", "ipad"],
    "bugs": [],
    "surfaces": ["relay-browser-back", "relay-browser-forward", "relay-browser-close"],
}


def run(q):
    if "ipad" not in str(q.variant.get("device", "")):
        q.fail("needs an iPad lane: › and ✕ are in Telegram's top bar there (a phone has them in ⋯)")
    q.flow_begin("N5", "two pages, ‹ and ›, ✕")
    open_browser(q)
    go(q, "long.html", ("Длинная страница", "Длинная"))
    go(q, "dns.html", "В корзину")
    q.step("‹ goes back to the first page, › forward to the second")
    q.tap(id="relay-browser-back")
    q.see(("Длинная страница", "Длинная"), ocr="only", timeout=10)
    q.tap(id="relay-browser-forward")
    q.see("В корзину", ocr="only", timeout=10)
    q.shot("forward-again")
    q.step("✕ closes the browser")
    q.tap(id="relay-browser-close")
    q.not_see(id="relay-browser-address", timeout=4)
