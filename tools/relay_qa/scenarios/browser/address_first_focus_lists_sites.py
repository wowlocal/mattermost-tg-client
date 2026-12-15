"""The first tap on the empty bar over the start page lists the person's sites, not an empty sheet (QA B6)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, open_browser  # noqa: E402

META = {
    "id": "browser/address-first-focus-lists-sites",
    "title": "The empty bar's first focus shows the sites",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-006"],
    "surfaces": ["relay-browser-address"],
}


def run(q):
    open_browser(q)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.see(q.L("Sites", "Сайты"), ocr="only", timeout=4)
    q.shot("first-focus")
    q.key("escape")
