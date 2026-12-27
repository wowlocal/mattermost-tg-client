"""⧉ shows how many tabs the person has (Chrome, the video's «Frankenbrowser»), and follows «+».

Spec flow UI4-F9 (docs/relay-browser-ui-v4.md): one page → ⧉ reads 1 → «+» → ⧉ on the new tab reads 2 → still true: the
overview lists two tabs (the number is the overview's «Ваши»).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, only_this_tab, open_tabs  # noqa: E402

META = {
    "id": "browser/tabs-button-count",
    "title": "⧉ shows the tab count",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F9"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar (docs/relay-browser-ui-v4.md)
    "tags": ["browser"],
    "bugs": [],
    "surfaces": ["relay-browser-", "relay-tab-"],
}


def run(q):
    q.flow_begin("UI4-F9", "one tab, then two; ⧉'s number")
    only_this_tab(q)
    go(q, "dns.html", "RTX 5070")
    q.see(("1 вкладка", "1 tab"), id="relay-browser-tabs", timeout=4)
    q.shot("count-one")
    open_tabs(q)
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=10)
    go(q, "dhl.html", "DHL", host="localhost")
    q.see(("2 вкладки", "2 tabs"), id="relay-browser-tabs", timeout=4)
    q.shot("count-two")
    open_tabs(q)
    q.expect_count(id="relay-tab-card-yours", n=2)
    q.tap(id="relay-tab-overview-done")
