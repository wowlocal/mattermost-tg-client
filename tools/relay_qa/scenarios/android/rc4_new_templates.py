"""Android: Vladimir's new chat cards (rc-4) as the real model posted them: calculator, photo cards, carousel (see
widgets/_rc4_templates.py). Lane hw-android (selftest-android, emulator-5660), its person logged in."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "widgets"))
from _rc4_templates import run_cards  # noqa: E402

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import ensure_login  # noqa: E402

META = {
    "id": "android/rc4-new-templates",
    "title": "rc-4: the real model's calculator, photo cards and carousel draw and respond (Android)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["VLAD-W1", "VLAD-W2", "VLAD-W3"],
    "tags": ["android", "widgets", "rc4"],
    "platforms": ["android"],
    "run_on": {"device": ["hw-android", "rc2-android"]},
}


def run(q):
    ensure_login(q)
    q.tap_text("Agent Browser", exact=True, timeout=15)
    time.sleep(4)
    run_cards(q)
