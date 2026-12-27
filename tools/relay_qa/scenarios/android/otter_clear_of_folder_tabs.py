"""Android: at its default place (top right, below the action bar) the otter keeps clear of the chat list's search field
and folder tabs (docs/relay-otter.md, decision 4: «clear of the search field and the first rows»).

Found by black-box QA on rc-4 (APK a41336750, lane rc2-android): after a cold launch the otter (310,112 96×104 dp) lies
on the right end of «Поиск чатов» (11,110 388×39) and on most of the «Engineering» folder tab (254,159 140×36),
including its unread badge; a tap on the right half of that tab opens the agent's sheet instead of the folder. iOS
keeps it bottom right above the tab bar (OTTE-012 fixed the same kind of overlap on iOS's search filters).

Flow: cold launch → the chat list → the otter's frame and the frames of the search field and the folder tabs →
still true: they do not intersect.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import ensure_login  # noqa: E402
from _android_otter import drag_to, otter as find_otter, place_top_right, screen_size  # noqa: E402

META = {
    "id": "android/otter-clear-of-folder-tabs",
    "title": "Android: the otter at its default corner does not lie on the search field or the folder tabs",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F1"],
    "tags": ["android", "otter", "regression"],
    "platforms": ["android"],
    "bugs": ["OTTE-019"],
}


def overlap(a, b):
    return max(0.0, min(a.x + a.w, b.x + b.w) - max(a.x, b.x)) * max(0.0, min(a.y + a.h, b.y + b.h) - max(a.y, b.y))


def run(q):
    ensure_login(q)
    # The default corner is bottom right; the overlap needs the corner the QA lane had saved from an earlier drag.
    w, h = screen_size(q)
    drag_to(q, find_otter(q), w - 70, h * 0.75)
    place_top_right(q)
    time.sleep(2.0)
    q.flow_begin("OTTER-F1", "the otter at its default place on the chat list")
    otter = q.see(id="relay-otter", timeout=8)
    els = q.screen()
    targets = [e for e in els if e.type in ("TextField", "EditText") and ("Поиск" in e.label or "Search" in e.label)]
    targets += [e for e in els if e.label.split("\n")[0] in ("Все чаты", "All Chats", "Engineering", "Design")]
    q.shot("chat-list-otter-default")
    q.check(bool(targets), "the search field and the folder tabs are on screen")
    hits = ["%s (%d dp²)" % (t.label.split("\n")[0], overlap(otter, t)) for t in targets if overlap(otter, t) > 0]
    q.log("otter %r; overlaps: %s" % (otter, hits))
    q.check(not hits, "the otter covers nothing of the search field or the folder tabs (covers: %s)" % ", ".join(hits))
