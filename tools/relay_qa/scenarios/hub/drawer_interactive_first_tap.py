"""An interactive widget's button in the Apps drawer works at the first tap, also past the first four.

QA 2026-12-14 (H8): with five interactive widgets the drawer's live pages went to the first four in its order; the
DNS cart (fifth) showed its picture and the first tap on «Добавить в корзину» did nothing. Seed: the drawer test
apps (drawer-tap-counter-*, drawer-pulse-*, drawer-cart-3) for the account: `seed drawer_apps` publishes them from
tools/relay_qa/fixtures/drawer-apps (rc-1; they were only on another agent's account).
"""
META = {
    "id": "apps/drawer-interactive-first-tap",
    "title": "Drawer: an interactive widget's button works at the first tap",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["DRAWER-F2"],
    "tags": ["hub", "apps", "drawer", "regression", "ipad"],
    "bugs": ["HUB-010"],
    "surfaces": ["relay-tabbar-accessory"],
}


def run(q):
    q.seed("drawer_apps")
    q.seed("wait", seconds=3.0)
    q.flow_begin("DRAWER-F2", "scroll to the cart, tap its button once")
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    q.swipe("up", distance=0.4)
    for _ in range(4):
        if q.find("Добавить в корзину", ocr="only"):
            break
        q.swipe("up", distance=0.45)
    q.see("Добавить в корзину", ocr="only", timeout=4)
    q.shot("cart-on-screen")
    q.tap_text("Добавить в корзину")
    # The first tap reaches the widget's own button: its task is queued (the fixture's harmless task) and the widget
    # says so with its own Open / Cancel.
    q.see("Отменить", ocr="only", timeout=6)
    q.shot("cart-first-tap-answered")
    q.tap_text("Отменить")
    q.see("Добавить в корзину", ocr="only", timeout=6)
    # The queued task's English title latched the browser's conversation language (its start page then reads
    # English for the next scenarios): put it back.
    q.setup("agent-browser", do="language", remember="clear")
