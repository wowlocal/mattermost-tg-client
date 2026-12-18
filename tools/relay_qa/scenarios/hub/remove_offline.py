"""Remove a card with no connection: it stays gone, and the server hears of it when the connection is back.

QA 2026-12-14 (H15, HUB-017): offline, Remove took the card away, the DELETE failed, and the next pull silently
brought the card back (the server never heard of it)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hub_common import card_id, fold_band, menu_tap, open_band, start  # noqa: E402

META = {
    "id": "hub/remove-offline",
    "title": "Remove a card offline; it stays removed",
    "spec": "docs/relay-hub-apps-qa.md",
    "flows": ["HUB-F9"],
    "tags": ["hub", "regression"],
    "bugs": ["HUB-017"],
    "surfaces": ["relay-hub-card-"],
    # the network conditioner (q.net) exists only on lanes with a net_port in devices.json
    "run_on": {"device": ["qa-hub", "rc-qa", "rc-qa-max", "rc-fix", "ac-1", "rc2", "hw", "rc3-full"]},
}


def run(q):
    start(q, "qa-a", "qa-b")
    q.flow_begin("HUB-F9", "remove while offline")
    open_band(q)
    q.see(id=card_id("qa-b"))
    q.net("offline")
    q.seed("wait", seconds=2.0)
    q.long_press(None, id=card_id("qa-b"), hold=1.0)
    menu_tap(q, "Remove", "Удалить")
    q.not_see(id=card_id("qa-b"), timeout=4)
    q.step("The connection comes back; the person leaves Relay and comes back to it")
    q.net("pass")
    q.seed("wait", seconds=3.0)
    q.home()
    q.launch(settle=6.0)
    fold_band(q)
    open_band(q)
    q.see(id=card_id("qa-a"), timeout=4)
    q.not_see(id=card_id("qa-b"), timeout=3)
    q.step("The server hears of the remove once the app has synced again")
    gone = False
    for _ in range(12):
        if "qa-b" not in q.seed("hub_list")["slugs"]:
            gone = True
            break
        q.seed("wait", seconds=5.0)
    q.check(gone, "the server removed the card")
    q.shot("band-after-offline-remove")
