"""«+» in the tab overview opens a NEW tab and keeps the page the person had open.

Owner-found bug (2026-12-14, browser v3 / 57cfdba86c): «+» replaced the current tab. Spec flow (docs/relay-browser-v2.md
3.1, with the post-condition the spec lacked): the person has a page open → taps ⧉ → taps «+» → sees a start page →
still true: ⧉ lists one more tab than before, and the earlier page is still there and opens.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/tab-plus-new-tab",
    "title": "«+» opens a new tab and keeps the current one",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F2"],
    "tags": ["browser", "regression", "smoke", "ipad"],
    "bugs": ["BROW-001"],
    "surfaces": ["relay-tab-"],
}


def run(q):
    q.flow_begin("TABS-F2", "a page is open; ⧉ → «+»")
    open_browser(q)
    go(q, "dns.html", "RTX 5070")
    open_tabs(q)
    before = q.inventory("relay-tab-card")
    q.check(len(before.get("relay-tab-card-yours", [])) == 1, "the overview lists the open page once")
    q.shot("overview-one-tab")

    q.step("Tap «+» (New Tab)")
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=10)
    q.shot("new-tab-start-page")

    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", +1, "«+» adds exactly one tab")
    q.shot("overview-two-tabs")

    q.step("Open the earlier page from the overview (its card shows the page's title or host)")
    q.tap(("Видеокарты", "RTX 5070", "127.0.0.1"), type="Button")
    q.see("RTX 5070", timeout=10)
    q.not_see(id="relay-tab-overview", timeout=3)
