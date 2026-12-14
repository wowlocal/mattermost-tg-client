"""«Готово» closes the overview and changes nothing.

Spec flow TABS-F4: a page is open → ⧉ → «Готово» → the same page is shown → still true: ⧉ lists the same tabs.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/tab-done-changes-nothing",
    "title": "Done closes the overview, nothing else changes",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F4"],
    "tags": ["browser", "smoke"],
    "surfaces": ["relay-tab-"],
}


def run(q):
    q.flow_begin("TABS-F4", "page open; ⧉ → Готово")
    open_browser(q)
    go(q, "dns.html", "RTX 5070")
    open_tabs(q)
    before = q.inventory("relay-tab-card")
    q.tap(id="relay-tab-overview-done")
    q.not_see(id="relay-tab-overview", timeout=3)
    q.see("RTX 5070")
    q.shot("page-after-done")
    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", 0, "Done changes no tabs")
    q.tap(id="relay-tab-overview-done")
