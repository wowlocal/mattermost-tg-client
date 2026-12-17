"""Touch and hold ‹ lists the pages back (Telegram's own browser toolbar); a row goes straight there.

Spec flow UI4-F5 (docs/relay-browser-ui-v4.md): the long page, then DNS in the same tab → hold ‹ → Telegram's context
menu lists the long page → tap it → sees the long page → still true: ⧉ lists the same tabs (one).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, only_this_tab, own_tabs  # noqa: E402

META = {
    "id": "browser/back-hold-history",
    "title": "Hold ‹ for the back list",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F5"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser"],
    "bugs": [],
    "surfaces": ["relay-browser-"],
}


def run(q):
    q.flow_begin("UI4-F5", "two pages in one tab; hold ‹")
    only_this_tab(q)
    go(q, "long.html", ("Длинная страница", "Длинная"))
    go(q, "dns.html", "В корзину")
    before = own_tabs(q)
    q.step("Touch and hold ‹")
    q.long_press(id="relay-browser-back", hold=1.0)
    q.see(("Длинная страница", "Длинная"), ocr="only", timeout=6)
    q.shot("back-list")
    q.step("Tap the long page in the list")
    q.tap_text(("Длинная страница", "Длинная"))
    q.not_see("В корзину", ocr="only", timeout=8)
    q.see(("Длинная страница", "Длинная"), ocr="only", timeout=8)
    q.shot("went-back")
    after = own_tabs(q)
    q.expect_delta(before, after, "relay-tab-card-yours", 0, "going back in a tab opens or closes no tab")
