"""Regression BROW-068: a tab closed with ✕ in Telegram's own minimized strip is the one «Открыть закрытую вкладку»
(touch and hold ⧉) brings back. The strip only drops its item; on rc-3's first build the browser heard nothing, so the
menu brought back an older closed tab or none (browser UI v4 review 4).

Story: the person has DNS and DHL as tabs, opens a third, Roveband, and closes it with hold ⧉ (so «the last closed
tab» is a known other page); DNS and DHL are in Telegram's strip. They open the strip and close DNS with its ✕, then
open DHL.
Hold ⧉ → «Открыть закрытую вкладку» → DNS is back: exactly one more tab, and not Roveband."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_tabs, own_tabs, two_tabs  # noqa: E402

META = {
    "id": "browser/strip-close-reopen",
    "title": "Hold ⧉ → Reopen Closed Tab brings back a tab closed in Telegram's strip",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F7"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser", "regression"],
    "bugs": ["BROW-068"],
    "surfaces": ["relay-browser-", "relay-tab-"],
}

DNS = ("RTX 5070", "Видеокарты")


def run(q):
    q.flow_begin("UI4-F7", "a tab closed in Telegram's strip, then hold ⧉ → Reopen")
    two_tabs(q)
    q.step("A third tab, Roveband, closed with hold ⧉ → «Закрыть вкладку» (the last closed tab before the story)")
    open_tabs(q)
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=10)
    go(q, "roveband.html", "Roveband")
    q.long_press(id="relay-browser-tabs", hold=1.0)
    q.tap_text(("Закрыть вкладку", "Close Tab"))
    q.not_see(id="relay-browser-address", timeout=6)

    q.step("Back on the chats: Telegram's strip holds DNS and DHL")
    q.see("DHL", ocr="only", timeout=8)
    q.shot("strip-two-tabs")

    q.step("Tap the strip: Telegram lists the minimized pages, each with ✕")
    q.tap_text("DHL", timeout=8)
    time.sleep(1.2)
    q.see(DNS, ocr="only", timeout=6)
    q.shot("strip-expanded")
    dns = [t for t in q.d.texts() if any(w in t.label for w in DNS)]
    q.check(bool(dns), "the DNS card in the strip")
    # The ✕ of Telegram's minimized card is not in the accessibility tree: it is the 56 pt button at the left end of the
    # card's title row (MinimizedHeaderNode), the row the page's title is read on; the card sits ~14 pt in from the edge.
    q.tap_xy(40, dns[0].cy, "✕ at the left end of the DNS card's title row in Telegram's strip")
    time.sleep(2.0)
    q.not_see(DNS, ocr="only", timeout=3)
    q.step("Open the page left in the strip (DHL)")
    q.tap_text("DHL Tracking", timeout=6)
    q.see(id="relay-browser-address", timeout=10)
    q.see("DHL", ocr="only", timeout=8)
    middle = own_tabs(q)
    q.check(len(middle.get("relay-tab-card-yours", [])) == 1, "the strip's ✕ closed DNS: one tab left (DHL)")

    q.step("Hold ⧉ → «Открыть закрытую вкладку»")
    q.long_press(id="relay-browser-tabs", hold=1.0)
    q.see(("Открыть закрытую", "Reopen Closed"), ocr="only", timeout=6)
    q.shot("tabs-menu-reopen")
    q.tap_text(("Открыть закрытую", "Reopen Closed"))
    q.see(DNS, ocr="only", timeout=12)
    q.not_see("Roveband", ocr="only", timeout=1)
    q.shot("dns-reopened")
    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(middle, after, "relay-tab-card-yours", +1, "Reopen adds exactly one tab")
    q.tap(id="relay-tab-overview-done")
