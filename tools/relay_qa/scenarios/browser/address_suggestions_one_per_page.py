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
from _common import FIXTURES, bar, cancel_typing, go, ipad_address_rows, is_ipad, open_browser, open_tabs  # noqa: E402

META = {
    "id": "browser/address-suggestions-one-per-page",
    "title": "Typing suggestions: one row per page",
    "spec": "docs/relay-browser-v2.md",
    "flows": ["N9"],
    "tags": ["browser", "regression", "ipad"],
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

    q.step("Visit two more pages, so the list holds three (each row is then tapped)")
    go(q, "dns.html", "RTX")
    go(q, "long.html", ("Длинная страница", "Длинная"))

    q.flow_begin("N9", "a new tab: the typing list shows the page once")
    open_tabs(q)
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=8)
    bar(q, "relay-browser-address", "Address", "Адрес")
    if is_ipad(q):
        # iPad: Telegram's «Последние посещения» list (no accessibility elements): its URL lines by OCR.
        q.see(("Последние посещения", "ПОСЛЕДНИЕ ПОСЕЩЕНИЯ", "Recently Visited", "RECENTLY VISITED"), ocr="only",
              timeout=8)
        q.shot("typing-sites")
        rows = ipad_address_rows(q, "127.0.0.1:8895/github.html")
        q.log("github rows (OCR): %s" % [t.label for t in rows])
        q.check(len(rows) == 1, "the page is listed %d times: %s" % (len(rows), [t.label for t in rows]))
    else:
        q.see(id="relay-browser-start-typing", timeout=6)
        q.see(id="relay-typing-site-0", timeout=6)
        q.shot("typing-sites")
        rows = [e for e in q.find(id="relay-typing-site-*") if "127.0.0.1/github.html" in e.label]
        q.log("github rows: %s" % [e.label for e in rows])
        q.check(len(rows) == 1, "the page is listed %d times: %s" % (len(rows), [e.label.split(",")[0] for e in rows]))
        sites = q.find(id="relay-typing-site-*")
        q.flow_begin("N9", "tap the page's row: the browser opens it")
        q.tap(id=rows[0].id)
        q.see("wowlocal", timeout=15)
        q.not_see(id="relay-browser-start-page", timeout=3)
        q.shot("opened-from-list")
        others = [e for e in sites if e.id != rows[0].id]
        if others:
            q.flow_begin("N9", "a new tab: tap another listed site, it opens")
            open_tabs(q)
            q.tap(id="relay-tab-overview-new")
            q.see(id="relay-browser-start-page", timeout=8)
            bar(q, "relay-browser-address", "Address", "Адрес")
            q.see(id="relay-browser-start-typing", timeout=6)
            # The list re-sorts by recency once github opened (its row is first now): pick the other site by what the
            # row says, not by the index it had before (2nd UX review: the old index opened github again).
            fresh = [e for e in q.find(id="relay-typing-site-*") if "github.html" not in e.label]
            q.check(bool(fresh), "another site is listed besides github: %s" % [e.label for e in q.find(id="relay-typing-site-*")])
            q.log("other site: %s" % fresh[0].label)
            q.tap(id=fresh[0].id)
            q.not_see(id="relay-browser-start-page", timeout=10)
            q.not_see(id="relay-browser-start-typing", timeout=3)
            q.not_see("wowlocal", timeout=3)          # github's page: the other site opened, not github again
            q.shot("opened-other-site")
            # Every row of the list opens its site (the rows are one control, one per site; how many depends on the
            # lane's history): a new tab, the address field, the row at each index in turn.
            n = len(sites)
            for index in range(min(n, 5)):
                open_tabs(q)
                q.tap(id="relay-tab-overview-new")
                q.see(id="relay-browser-start-page", timeout=8)
                bar(q, "relay-browser-address", "Address", "Адрес")
                q.see(id="relay-browser-start-typing", timeout=6)
                row = q.find(id="relay-typing-site-%d" % index)
                if not row:
                    q.log("row %d is not listed now (the list is shorter in this tab)" % index)
                    continue
                q.log("row %d: %s" % (index, row[0].label))
                q.tap(id="relay-typing-site-%d" % index)
                q.not_see(id="relay-browser-start-page", timeout=10)
                q.not_see(id="relay-browser-start-typing", timeout=3)
        return
    cancel_typing(q)
    q.see(id="relay-browser-start-page", timeout=6)
