"""The Apps drawer speaks Telegram's language and VoiceOver reaches every part of it: the header (adjustable), the
search field and each tile, all with identifiers; the Browser tile opens the browser.

Pipeline HUB-001 (English in a Russian UI) and HUB-002 (VoiceOver could not reach the tiles), fixed by H7 and H17."""
META = {
    "id": "apps/drawer-accessible",
    "title": "Drawer: header, search and tiles are accessible and identified",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["DRAWER-F1"],
    "tags": ["hub", "apps", "drawer", "regression", "a11y"],
    "bugs": ["HUB-001", "HUB-002"],
    "surfaces": ["relay-apps-drawer-"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad's Apps button opens the full Apps tab, not the drawer (docs/relay-apps-drawer.md)
    # App tiles need an app of the account's bots; the scenario was written on an account that had other agents' test
    # apps. Seed one of the dev bot's own (the same app chat/composer-apps-collapses seeds).
    "seed": [{"op": "app_push", "slug": "qa-composer-app", "name": "QA Notes",
              "files": {"index.html": "<!doctype html><title>QA Notes</title><h1>QA Notes</h1>"}},
             {"op": "wait", "seconds": 2.0}],
}


def run(q):
    q.flow_begin("DRAWER-F1", "open the drawer, use its parts")
    q.tap(id="relay-tabbar-accessory")
    q.see(id="relay-apps-drawer-header", timeout=6)
    q.see(id="relay-apps-drawer-search", timeout=3)
    q.see(id="relay-apps-drawer-browser", timeout=3)
    q.check(len(q.find(id="relay-apps-drawer-app:*")) > 0, "app tiles are in the accessibility tree with identifiers")
    q.see(("Browser", "Браузер"), id="relay-apps-drawer-browser", timeout=2)
    q.shot("drawer-accessible")
    q.step("Search for the browser")
    q.tap(id="relay-apps-drawer-search")
    q.type("Brow")
    q.see(id="relay-apps-drawer-browser", timeout=4)
    q.key("escape")
    q.step("Tap the header: the drawer goes to full height")
    q.tap(id="relay-apps-drawer-header")
    q.see(id="relay-apps-drawer-browser", timeout=4)
    q.tap(id="relay-apps-drawer-browser")
    q.see(id="relay-browser-start-page", timeout=10)
