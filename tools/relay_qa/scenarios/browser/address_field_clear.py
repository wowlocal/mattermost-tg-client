"""The focused address bar's field and its clear button work by touch (rc-1: BROW-042 gave them identifiers; no
scenario touched them). Type in the field, clear it with ✕ inside the field, type again: the start page's typing list
follows; leaving changes nothing (no page opened)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, open_browser  # noqa: E402

META = {
    "id": "browser/address-field-clear",
    "title": "The address field and its clear button",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["N9"],
    "tags": ["browser"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: Relay's typing list; the iPad keeps Telegram's address list (docs/relay-browser-v2.md, Phase 2)
    "bugs": [],
    "surfaces": ["relay-browser-address", "relay-browser-start"],
}


def run(q):
    q.flow_begin("N9", "type, clear, type again, leave")
    open_browser(q)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.see(id="relay-browser-start-typing", timeout=6)
    q.tap(id="relay-browser-address-field")
    q.type("qa-clear-test")
    q.see("qa-clear-test", timeout=4)
    q.tap(id="relay-browser-address-clear")
    q.not_see("qa-clear-test", ocr="only", timeout=3)
    q.shot("address-cleared")
    # An empty place of the list, under its last suggestion: the list's middle is a site once the history has six.
    area = q.find(id="relay-browser-start-typing")[0]
    q.check(not [e for e in q.d.elements() if (e.id or "").startswith("relay-typing-") and e.y + e.h > area.y + area.h - 130],
            "the list's lower part is empty")
    q.tap_xy(area.x + 120, area.y + area.h - 100, "an empty place of the typing list")
    q.tap(("Cancel", "Отмена", "Close", "Закрыть"), exact=True)
    q.see(id="relay-browser-start-page", timeout=6)
    q.not_see("qa-clear-test", ocr="only", timeout=2)
