"""A local address typed without a scheme opens (BROW-007, B7: `127.0.0.1:8895/…` + Go did nothing and history
recorded «about:blank»). Spec flow START-F2: person types `127.0.0.1:8895/long.html`, Go → sees the page."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import FIXTURES, bar, open_browser  # noqa: E402

META = {
    "id": "browser/typed-local-address",
    "title": "A scheme-less local address opens over http",
    "spec": "docs/relay-browser-tabs-spec.md",
    "flows": ["START-F2"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-007"],
}


def run(q):
    q.flow_begin("START-F2", "type 127.0.0.1:8895/long.html without http://, Go")
    open_browser(q)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.type("%s/long.html" % FIXTURES)
    q.key("return")
    q.see(("Длинная страница", "Длинная"), timeout=15)
    q.not_see(id="relay-browser-start-page", timeout=2)
    q.shot("local-address-page")
