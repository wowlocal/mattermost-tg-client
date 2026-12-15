"""Shared steps for browser scenarios (files starting with _ are not scenarios)."""

FIXTURES = "127.0.0.1:8895"   # tools/relay-browser-v2-fixtures, served on the mini, shared to Mojo


def open_browser(q):
    """Apps (the tab bar's accessory) → the Browser tile → the start page, as a person does."""
    q.step("Open Apps and tap Browser")
    q.tap(id="relay-tabbar-accessory")
    # The drawer's tiles are not in the accessibility tree (a11y bug) and are English in a Russian UI (l10n bug):
    # the tile is found by its visible text, in either language.
    q.tap_text(("Браузер", "Browser"), exact=True)
    q.see(id="relay-browser-start-page", timeout=10)


def bar(q, ident, en, ru):
    """A bar button by its identifier (relay-browser-*), or by its label on builds before the identifiers."""
    if q.find(id=ident):
        q.tap(id=ident)
    else:
        q.tap(q.L(en, ru), exact=True)


def go(q, path, expect, host=None):
    """Type an address in the bar and wait for text of the page. `host` swaps 127.0.0.1 for another name of the same
    fixture server (localhost), so two tabs can be told apart by the host their cards show."""
    q.step("Type %s in the address bar" % path)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.type("http://%s/%s" % (FIXTURES.replace("127.0.0.1", host) if host else FIXTURES, path))
    q.key("return")
    q.see(expect, timeout=15)


def open_tabs(q):
    q.step("Tap ⧉ (Tabs)")
    bar(q, "relay-browser-tabs", "Tabs", "Вкладки")
    q.see(id="relay-tab-overview", timeout=6)
