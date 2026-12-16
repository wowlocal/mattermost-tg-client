"""The typing suggestions list a page once, whatever address variant it was seen at (rc-2, owner's screenshot: two rows
«github.com/wowlocal/relay-android/pull/1» and «…/pull/1/files», the same title).

A pull request's tabs change the address in the page (`history.pushState`) and keep the page's title; the browser
records each address as a visit, and the list showed one row per address. Here the GitHub fixture is opened by typing,
then its tab is switched the way GitHub does it (SETUP: the page's own `history.pushState`, which is not what is
tested), and the same page is typed again with a query and a fragment. A new tab's typing list must
show the page once.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import FIXTURES, bar, go, open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/address-suggestions-one-per-page",
    "title": "Typing suggestions: one row per page",
    "spec": "docs/relay-browser-v2.md",
    "flows": ["N9"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-064"],
    "surfaces": ["relay-browser-address", "relay-typing-site"],
}

PAGE = "%s/github.html" % FIXTURES


def run(q):
    q.setup("agent-browser", do="clear-history")
    q.flow_begin("N9", "see one page at several addresses")
    open_browser(q)
    go(q, "github.html", "wowlocal")
    q.step("The page switches to its Files tab (its own pushState, as GitHub's pull request tabs do)")
    out = q.setup("agent-browser", do="js", code="history.pushState({}, '', '/github.html/files'); return location.href")
    q.log("pushState -> %s" % out)
    time.sleep(1.5)
    q.step("Type the same page again with a query and a fragment")
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.type("http://%s?tab=checks#top" % PAGE)
    q.key("return")
    q.see("wowlocal", timeout=15)

    q.flow_begin("N9", "a new tab: the typing list shows the page once")
    open_tabs(q)
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=8)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.see(id="relay-browser-start-typing", timeout=6)
    q.see(id="relay-typing-site-0", timeout=6)
    q.shot("typing-sites")
    rows = [e for e in q.find(id="relay-typing-site-*") if "127.0.0.1/github.html" in e.label]
    q.log("github rows: %s" % [e.label for e in rows])
    q.check(len(rows) == 1, "the page is listed %d times: %s" % (len(rows), [e.label.split(",")[0] for e in rows]))
    q.tap(id="relay-browser-address-cancel")
    q.see(id="relay-browser-start-page", timeout=6)
