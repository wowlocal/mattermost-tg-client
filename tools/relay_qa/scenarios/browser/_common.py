"""Shared steps for browser scenarios (files starting with _ are not scenarios)."""

FIXTURES = "127.0.0.1:8895"   # tools/relay-browser-v2-fixtures, served on the mini, shared to Mojo


def open_browser(q):
    """Apps (the tab bar's accessory) → the Browser tile → the start page, as a person does."""
    q.step("Open Apps and tap Browser")
    q.tap(id="relay-tabbar-accessory")
    # Since HUB-002 the drawer's tiles are in the accessibility tree with identifiers: prefer the identifier (OCR of
    # the tile's small label misses now and then); the visible text on builds before it.
    if q.wait_for(id="relay-apps-drawer-browser", timeout=4):
        q.tap(id="relay-apps-drawer-browser")
    else:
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


def is_ipad(q):
    """The regular-width layout (iPad): the browser shows Telegram's own address list there, not Relay's typing list."""
    app = next((e for e in q.screen() if e.type == "Application"), None)
    return bool(app and app.w >= 700)


def typing_ready(q):
    """The bar is in its typing state. iPhone: Relay's typing list (relay-browser-start-typing). iPad: Telegram's own
    address list (BrowserAddressListComponent), which is not in the accessibility tree and appears only with history,
    so the focused field is the sign there."""
    if is_ipad(q):
        q.see(id="relay-browser-address-field", timeout=6)
    else:
        q.see(id="relay-browser-start-typing", timeout=6)


def ipad_address_rows(q, needle):
    """iPad: the address list's rows whose URL line contains `needle`, read by OCR (Telegram's list has no
    accessibility elements)."""
    return [t for t in q.d.texts() if needle in t.label.replace(" ", "")]


def cancel_typing(q):
    """Leave the bar's typing state as a person does: «Отмена» (relay-browser-address-cancel) on iPhone; on iPad the
    bar has no cancel button, a tap on the page below the address list ends editing."""
    if q.find(id="relay-browser-address-cancel") or not is_ipad(q):
        q.tap(id="relay-browser-address-cancel")
    else:
        q.tap_xy(q.screen_w / 2, q.screen_h * 0.75, "the page below the address list (iPad: the bar has no cancel)")
