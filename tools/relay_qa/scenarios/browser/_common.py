"""Shared steps for browser scenarios (files starting with _ are not scenarios)."""
import time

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


# Browser UI v4 (docs/relay-browser-ui-v4.md) -------------------------------------------------------------------------

def only_this_tab(q):
    """Opens the browser and closes every other tab of the person's in the overview (✕ on each card but the current
    one), so the tab order starts with this start page. Earlier scenarios leave tabs behind."""
    open_browser(q)
    open_tabs(q)
    for _ in range(12):
        cards = q.find(id="relay-tab-card-yours-open")
        others = [c for c in cards if not any(w in (c.label or "") for w in ("текущая", "current"))]
        if not others:
            break
        closes = q.find(id="relay-tab-card-close-yours")
        if not closes:
            break
        pic = others[0]
        # ✕ sits in the card's footer, under the right end of its picture.
        target = min(closes, key=lambda c: abs(c.cx - (pic.x + pic.w - 18)) + abs(c.cy - (pic.y + pic.h + 22)))
        q.tap_xy(target.cx, target.cy, "✕ of a tab left by an earlier scenario (the cards share its identifier)")
        q.tapped_ids.add("relay-tab-card-close-yours")
    q.tap(id="relay-tab-overview-done")
    q.see(id="relay-browser-start-page", timeout=6)


def two_tabs(q):
    """The DNS page, then «+» and DHL on localhost: the person's only two tabs, DHL on screen and last in the order."""
    only_this_tab(q)
    go(q, "dns.html", "RTX 5070")
    open_tabs(q)
    q.tap(id="relay-tab-overview-new")
    q.see(id="relay-browser-start-page", timeout=10)
    go(q, "dhl.html", "DHL", host="localhost")


def own_tabs(q):
    """The overview's «Ваши» cards (opens ⧉ and closes it again with «Готово»)."""
    open_tabs(q)
    inventory = q.inventory("relay-tab-card")
    q.tap(id="relay-tab-overview-done")
    q.not_see(id="relay-tab-overview", timeout=4)
    return inventory


def swipe_bar(q, direction):
    """A swipe on the bottom address capsule (a real finger drag from its centre)."""
    address = q.wait_for(id="relay-browser-address", timeout=6)
    q.check(bool(address), "the address capsule is on screen")
    e = address[0]
    q.screen()
    room = (e.cx if direction == "left" else q.screen_w - e.cx) - 8
    q.swipe(direction, at=e, distance=min(0.45, room / q.screen_w), settle=2.5)


def seed_chat_links(q, tag, n=6):
    """«Из ваших чатов» lists links from the person's own chats: a lane whose person never got any (a fresh rc-3 lane)
    has no such section. The person posts one message with `n` links in Town Square (SEED, server side); the caller
    deletes it with `q.seed("person_delete", post_id=…)` afterwards."""
    links = ["https://%s-%d.example.org/" % (tag, i) for i in range(n)]
    posted = q.seed("person_post", message="QA %s %s" % (tag, " ".join(links)))
    q.seed("wait", seconds=4.0)
    return posted


def menu_row(q, ru, en, timeout=6.0):
    """A row of Telegram's context menu (no identifiers: by its text on the screen) as `(label, exact)` for
    `q.tap_text(label, exact=exact)`. At the largest text sizes a long row wraps («Закрыть» / «вкладку») and OCR reads
    its lines apart: then the row's first line, matched whole («Закрыть» is not «закрытую»)."""
    whole = (ru, en)
    first = (ru.split()[0], en.split()[0])
    deadline = time.time() + timeout
    while True:
        found = q.find(whole, ocr="only")
        if found:
            label, exact = whole, False
            break
        found = q.find(first, ocr="only", exact=True)
        if found:
            label, exact = first, True
            break
        if time.time() > deadline:
            q.fail('expected to see the menu row "%s" / "%s"' % (ru, en))
        time.sleep(0.4)
    q.assertions += 1
    q.log("SEE menu row %r" % found[0])
    return label, exact
