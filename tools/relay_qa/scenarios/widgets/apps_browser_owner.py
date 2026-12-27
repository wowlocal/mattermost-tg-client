"""The Apps-to-browser matrix (_apps_browser_matrix.py) on a copy of the owner's «Горячее у DHH», as a card and full screen."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _apps_browser_matrix import run_matrix  # noqa: E402

META = {
    "id": "widgets/apps-browser-owner",
    "title": "From Apps to the browser: compact and rich tiles, the card, full screen (the owner's app)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["LINK-F6"],
    "tags": ["widgets", "hub", "apps", "regression"],
    "bugs": ["HUB-029", "HUB-030"],
    "platforms": ["ios", "android"],
}


def run(q):
    q.flow_begin("LINK-F6", "one tap opens the browser on top; closing it comes back")
    run_matrix(q, owner=True)
