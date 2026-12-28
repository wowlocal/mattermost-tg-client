"""Apps → Browser opens the start page without raising the keyboard; an address typed in the bar opens.

Spec flows TABS-F1 and START-F1 (docs/relay-browser-tabs-spec.md).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import go, open_browser  # noqa: E402

META = {
    "start_at_chats": True,
    "id": "browser/start-page-opens",
    "title": "The start page opens without a keyboard; a typed address loads",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["TABS-F1", "START-F1"],
    "tags": ["browser", "smoke", "ipad"],
}


def run(q):
    q.flow_begin("TABS-F1", "Apps → Browser")
    open_browser(q)
    q.not_see(id="inputView", timeout=1.5)          # the keyboard is not raised by itself
    q.see(q.L("Search or address", "Поиск или адрес"))
    q.shot("start-page")
    q.flow_begin("START-F1", "type an address, Go")
    go(q, "long.html", ("Длинная страница", "Длинная"))
    q.shot("typed-address-page")
