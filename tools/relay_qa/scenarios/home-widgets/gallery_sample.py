"""The widget gallery's sample reads as a real card: the parcel's eta says what it is («Доставка в чт» / «Arrives
Thu»), on the medium and the large page of Relay's gallery (HOME-F1's gallery step).

Found 2026-12-16 on rc-2 142bee642f (HOME-012): a lone «Чт» (EN «Thu») sat under «Отправлена» with nothing saying
what it was (the sample's fields had eta «Чт»)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import open_gallery  # noqa: E402

META = {
    "id": "home-widgets/gallery-sample",
    "title": "The gallery's sample card: its eta has its words, no bare weekday",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F1"],
    "tags": ["home-widgets", "regression"],
    "bugs": ["HOME-012"],
    "run_on": {"device": ["hw", "rc2", "rc-fresh", "rc3-full"]},
}

ETA = ("Доставка в чт", "Arrives Thu")
BARE = ("чт", "thu")


def check_page(q, size):
    preview = open_gallery(q, size)
    time.sleep(1.0)
    # the preview's own crop (Vision reads a widget's small lines better alone), and the whole screen in case the
    # element's frame is not the drawn card's
    texts = q.d.texts_in(preview.x, preview.y, preview.w, preview.h) if preview.w > 0 and preview.h > 0 else []
    texts += [t for t in q.d.texts() if preview.y - 40 <= t.cy <= preview.y + preview.h + 40]
    labels = [t.label.strip() for t in texts]
    q.log("GALLERY-%s %s" % (size.upper(), " | ".join(labels)))
    q.check(any(e.lower() in l.lower() for e in ETA for l in labels),
            "the %s sample says when the parcel arrives (%s): %r" % (size, " / ".join(ETA), labels))
    q.check(not any(l.lower().strip(" .") in BARE for l in labels),
            "the %s sample has no bare weekday line" % size)
    q.home()
    time.sleep(1.0)
    q.home()
    time.sleep(1.0)


def run(q):
    q.launch()
    time.sleep(3)
    q.home()
    time.sleep(1.5)
    q.flow_begin("HOME-F1", "the gallery's sample")
    check_page(q, "m")
    check_page(q, "l")
