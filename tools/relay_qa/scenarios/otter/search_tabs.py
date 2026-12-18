"""OTTER-F1 / decision 3 (QA, black box): on the chat list's search the floating tab bar gives way to Telegram's search
filter strip («Чаты · Медиа · Ссылки · Файлы · …») at the bottom; the otter at its bottom-right default must stay
above that strip, as it stays above the tab bar, so its right end (the next filters) stays tappable."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, expect, otter, reset, to_root  # noqa: E402

META = {"id": "otter/search-tabs", "title": "On the chat list's search the otter keeps clear of the filter strip",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F1"], "tags": ["otter", "regression"], "bugs": ["OTTE-012"],
        "surfaces": [OTTER], "run_on": {"size": ["large", "small", "default"]}}

FILTERS = (("Chats", "Чаты"), ("Media", "Медиа"), ("Links", "Ссылки"), ("Files", "Файлы"))


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    q.flow_begin("OTTER-F1", "the chat list's search")
    # The search field folds away once the list has scrolled: a pull down brings it back.
    for _ in range(2):
        if q.find(q.L("Search", "Поиск"), ocr="only", above=q.screen_h * 0.4):
            break
        q.swipe("down", at=(0.5, 0.45), distance=0.25)
        time.sleep(1.0)
    q.tap_text(q.L("Search", "Поиск"), above=q.screen_h * 0.4)
    time.sleep(1.2)
    q.type("Saved")
    time.sleep(1.5)
    q.screen()
    strip = []
    for pair in FILTERS:
        strip += [t for t in q.find(q.L(*pair), exact=True, ocr="only") if t.cy > q.screen_h * 0.75]
    expect(q, bool(strip), "no search filter strip at the bottom")
    top = min(t.y for t in strip) - 8   # the strip's capsule reaches a little above its labels
    o = otter(q)
    q.log("otter %.0f..%.0f, filter strip top ~%.0f (%s)" % (o.y, o.y + o.h, top, ", ".join(t.label for t in strip)))
    q.shot("search")
    expect(q, o.y + o.h <= top + 2, "the otter (bottom %.0f) covers the search filter strip (top ~%.0f)" % (o.y + o.h, top))
    # The search's ✕ (round, right of the field; no label in the tree).
    q.tap_xy(q.screen_w - 37, 105, "the search's ✕")
    time.sleep(1.0)
    to_root(q, "chats")
