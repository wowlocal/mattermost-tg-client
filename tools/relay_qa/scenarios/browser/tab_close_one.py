"""✕ on a card removes exactly that tab; the other tab stays and opens.

Spec flow TABS-F3 (docs/relay-browser-tabs-spec.md): two tabs → ⧉ → ✕ on the earlier page's card → the overview
lists one tab → still true: the remaining tab is the one not closed.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, go, is_ipad, open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/tab-close-one",
    "title": "✕ closes exactly that tab",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F3"],
    "tags": ["browser", "regression", "ipad"],  # split view creates a second tab without a minimized strip
    "bugs": ["BROW-008"],
    "surfaces": ["relay-tab-"],
}


def run(q):
    q.flow_begin("TABS-F3", "two tabs; ✕ on the DNS card")
    open_browser(q)
    go(q, "dns.html", "RTX 5070")
    if is_ipad(q):
        open_tabs(q)
        q.tap(id="relay-tab-overview-new")
        q.see(id="relay-browser-start-page", timeout=10)
    else:
        # BROW-008 needs one *minimized* tab. On the broken build "+" replaced it (BROW-001),
        # so the test used to stop before the close button. Make this setup independent of "+".
        bar(q, "relay-browser-menu", "Menu", "Меню")
        q.tap_text(("Minimize to Chat", "Свернуть в чат"), exact=True)
        q.see(id="relay-tabbar-accessory")
        open_browser(q)
    go(q, "dhl.html", "DHL", host="localhost")
    open_tabs(q)
    before = q.inventory("relay-tab-card")
    q.check(len(before.get("relay-tab-card-yours", [])) == 2, "two tabs listed before closing")
    q.shot("overview-two-pages")
    q.step("Tap ✕ on the DNS card")
    # The cards' close buttons share one identifier; the DNS card is the one whose picture says RTX/DNS.
    cards = q.find(id="relay-tab-card-close-yours")
    q.check(len(cards) == 2, "each tab has a close button")
    dns = [c for c in q.find(("Видеокарты", "RTX 5070", "127.0.0.1"), type="Button")]
    q.check(bool(dns), "the DNS card is on screen")
    target = min(cards, key=lambda c: abs(c.cx - dns[0].cx) + abs(c.cy - dns[0].cy))
    q.tap_xy(target.cx, target.cy, "the close button of the DNS card (several cards share its identifier)")
    q.tapped_ids.add("relay-tab-card-close-yours")
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", -1, "✕ removes exactly one tab")
    q.not_see(("Видеокарты", "127.0.0.1"), type="Button", ocr=False, timeout=2)
    q.see(("DHL", "localhost"), type="Button", ocr=False)
    q.shot("overview-after-close")
