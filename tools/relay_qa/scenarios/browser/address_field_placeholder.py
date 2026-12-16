"""The empty address field shows its placeholder «Поиск или адрес» (rc-2, owner's screenshot; docs/relay-browser-v2.md
3.3: «The bar's placeholder is «Поиск или адрес»»).

Focused over the start page, the field was empty with only the cursor: the placeholder was shown only after an edit
(typing and erasing) or a new address. Read by OCR (the visible pixels), since the field's VoiceOver label is the same
text and is there either way.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, open_browser  # noqa: E402

META = {
    "id": "browser/address-field-placeholder",
    "title": "The empty address field shows «Поиск или адрес»",
    "spec": "docs/relay-browser-v2.md",
    "flows": ["N9"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-063"],
    "surfaces": ["relay-browser-address"],
}

PLACEHOLDER = ("Поиск или адрес", "Search or address")


def placeholder_in_field(q, timeout):
    """The placeholder's text drawn inside the field (not the resting capsule's: that one is hidden while editing)."""
    field = q.see(id="relay-browser-address-field", timeout=6)
    found = q.wait_for(PLACEHOLDER, ocr="only", timeout=timeout)
    return [t for t in (found or []) if field.y - 6 <= t.cy <= field.y + field.h + 6]


def run(q):
    q.flow_begin("N9", "focus the empty bar over the start page")
    open_browser(q)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.see(id="relay-browser-start-typing", timeout=6)
    q.shot("empty-field")
    q.check(placeholder_in_field(q, 4), "the empty address field shows no «Поиск или адрес»")

    q.flow_begin("N9", "type, then clear: the placeholder goes and comes back")
    q.tap(id="relay-browser-address-field")
    q.type("qa-placeholder")
    q.see("qa-placeholder", timeout=4)
    q.check(not placeholder_in_field(q, 1), "the placeholder stays over typed text")
    q.tap(id="relay-browser-address-clear")
    q.check(placeholder_in_field(q, 4), "the cleared field shows no «Поиск или адрес»")
    q.shot("cleared-field")
    q.tap(id="relay-browser-address-cancel")
    q.see(id="relay-browser-start-page", timeout=6)
