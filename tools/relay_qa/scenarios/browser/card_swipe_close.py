"""In the tab overview a card swiped sideways closes that tab (Safari, Chrome; Telegram's minimized browsers).

Spec flow UI4-F8 (docs/relay-browser-ui-v4.md): two tabs → ⧉ → swipe the DNS card sideways → the overview lists one
tab fewer → still true: the DHL card is the one left, and it opens.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_tabs, two_tabs  # noqa: E402

META = {
    "id": "browser/card-swipe-close",
    "title": "Swipe a card sideways to close it",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F8"],
    "tags": ["browser", "smoke", "ipad"],
    "bugs": [],
    "surfaces": ["relay-tab-"],
}


def run(q):
    q.flow_begin("UI4-F8", "two tabs; swipe the DNS card away")
    two_tabs(q)
    open_tabs(q)
    before = q.inventory("relay-tab-card")
    q.check(len(before.get("relay-tab-card-yours", [])) == 2, "two tabs listed before the swipe")
    dns = q.find(("Видеокарты", "RTX 5070", "127.0.0.1"), type="Button")
    q.check(bool(dns), "the DNS card is on screen")
    q.shot("overview-before-card-swipe")
    card = dns[0]
    q.screen()
    # Toward the side with room (a card in the left column goes right): the swipe must travel past a third of the card.
    left = card.cx > q.screen_w / 2
    q.step("Swipe the DNS card to the %s" % ("left" if left else "right"))
    room = (card.cx if left else q.screen_w - card.cx) - 4
    q.swipe("left" if left else "right", at=card, distance=room / q.screen_w, settle=1.8)
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", -1, "the swipe closes exactly that tab")
    q.not_see(("Видеокарты", "127.0.0.1"), type="Button", ocr=False, timeout=2)
    q.see(("DHL", "localhost"), type="Button", ocr=False)
    # The section header stays where it was (review: rebuilt headers flew in from the corner during the reflow).
    q.see(("ВАШИ", "YOURS"), ocr="only", timeout=3)
    q.shot("overview-after-card-swipe")
    q.step("The card left opens")
    q.tap(("DHL", "localhost"), type="Button")
    q.see("DHL", ocr="only", timeout=10)
    q.not_see(id="relay-tab-overview", timeout=3)
