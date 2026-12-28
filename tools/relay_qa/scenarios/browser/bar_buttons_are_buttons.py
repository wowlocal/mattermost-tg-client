"""The browser bar's controls are buttons for VoiceOver, with identifiers and words in Telegram's language
(pipeline BROW-011: Back, Address, Tabs and Menu were plain groups; «Back» stayed English in a Russian UI).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402

META = {
    "id": "browser/bar-buttons-are-buttons",
    "title": "The bar's ‹, address, ⧉ and ⋯ are labelled buttons",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["browser", "regression", "a11y", "ipad"],
    "bugs": ["BROW-011"],
    "surfaces": ["relay-browser-"],
}


def run(q):
    open_browser(q)
    go(q, "dns.html", "RTX 5070")
    for ident, en, ru in (("relay-browser-back", "Back", "Назад"), ("relay-browser-address", "Address", "Адрес"),
                          ("relay-browser-tabs", "Tabs", "Вкладки"), ("relay-browser-menu", "Menu", "Меню")):
        q.step("%s is a button with its label" % ident)
        found = q.find(id=ident)
        q.check(bool(found), "%s is on screen" % ident)
        if found:
            q.check(found[0].type == "Button", "%s is a Button (was %s)" % (ident, found[0].type))
            q.check(found[0].label == q.L(en, ru), "%s reads «%s» (was «%s»)" % (ident, q.L(en, ru), found[0].label))
    q.shot("bar-buttons")
    q.step("‹ goes back a page")
    go(q, "long.html", ("Длинная страница", "Длинная"))
    q.tap(id="relay-browser-back")
    q.see("RTX 5070", timeout=10)
