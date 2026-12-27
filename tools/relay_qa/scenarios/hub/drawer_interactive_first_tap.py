"""An interactive widget's button in the Apps drawer works at the first tap, also past the first four.

QA 2026-12-14 (H8): with five interactive widgets the drawer's live pages went to the first four in its order; the
DNS cart (fifth) showed its picture and the first tap on «Добавить в корзину» did nothing. Seed: the drawer test
apps (drawer-tap-counter-*, drawer-pulse-*, drawer-cart-3) for the account: `seed drawer_apps` publishes them from
tools/relay_qa/fixtures/drawer-apps (rc-1; they were only on another agent's account).
"""
import time


META = {
    "id": "apps/drawer-interactive-first-tap",
    "title": "Drawer: an interactive widget's button works at the first tap",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["DRAWER-F2"],
    "tags": ["hub", "apps", "drawer", "regression", "ipad"],
    "bugs": ["HUB-010"],
    "surfaces": ["relay-tabbar-accessory"],
}


def order(drawer):
    """Positions of the five interactive fixture widgets in the order actually used by the drawer."""
    keys = drawer.get("topWidgets", []) + drawer.get("moreWidgets", [])
    return [k for k in keys if k.startswith(("widget:drawer-tap-counter-", "widget:drawer-pulse-", "widget:drawer-cart-"))
            and k.endswith(("/count", "/streak", "/dns-cart"))]


def cart_key(q):
    # Publishing new fixture versions doesn't reset an existing layout. A cart already at the top
    # always got one of the four live pages, even on the build that lost the fifth tile's first tap.
    state = q.setup("apps", do="pull")
    layout = (state.get("extra") or state).get("layout", [])
    carts = [k.rsplit(":", 1)[0] for k in layout if k.startswith("widget:drawer-cart-3") and "/dns-cart:" in k]
    q.check(len(carts) == 1, "the drawer fixture has exactly one cart")
    return carts[0]


def run(q):
    q.seed("drawer_apps")
    q.seed("wait", seconds=3.0)
    q.screen()
    cart = cart_key(q) if q.screen_w < 700 else None
    try:
        if cart:
            for _ in range(2):
                q.setup("relevance", do="show-less", target=cart)
        first_tap(q, cart)
    finally:
        if cart:
            q.setup("relevance", do="forget", target=cart)
        q.setup("agent-browser", do="language", remember="clear")


def first_tap(q, cart):
    q.flow_begin("DRAWER-F2", "scroll to the cart, tap its button once")
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    q.swipe("up", distance=0.4)
    if cart:
        state = q.setup("nav", do="state")
        widgets = order((state.get("extra") or state).get("drawer", {}))
        q.log("interactive fixtures: %s" % widgets)
        q.check(cart in widgets and widgets.index(cart) >= 4, "four interactive widgets precede the cart")
    for _ in range(8):
        if q.find("Добавить в корзину", ocr="only"):
            break
        q.swipe("up", distance=0.35)
    q.see("Добавить в корзину", ocr="only", timeout=4)
    time.sleep(1.0)  # let the scrolled sheet settle before the first (and only) tap
    q.shot("cart-on-screen")
    q.tap_text("Добавить в корзину")
    # The first tap reaches the widget's own button: its task is queued (the fixture's harmless task) and the widget
    # says so with its own Open / Cancel.
    q.see("Отменить", ocr="only", timeout=6)
    q.shot("cart-first-tap-answered")
    q.tap_text("Отменить")
    q.see("Добавить в корзину", ocr="only", timeout=6)
