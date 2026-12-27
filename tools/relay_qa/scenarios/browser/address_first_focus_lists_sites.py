"""The first tap on the empty bar over the start page lists the person's sites, not an empty sheet (QA B6)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, go, open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/address-first-focus-lists-sites",
    "title": "The empty bar's first focus shows the sites",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: Relay's typing list; the iPad keeps Telegram's address list (docs/relay-browser-v2.md, Phase 2)
    "bugs": ["BROW-006"],
    "surfaces": ["relay-browser-address"],
}


def run(q):
    open_browser(q)
    # The person has sites: visit one first (the scenario was written on an account with history; on a fresh one,
    # or after another scenario cleared it, there is nothing to list — that case is browser/address-focus-empty-history)
    go(q, "dns.html", "RTX 5070")
    open_tabs(q)
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=10)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.see(q.L("Sites", "Сайты"), ocr="only", timeout=4)
    q.shot("first-focus")
    q.key("escape")
