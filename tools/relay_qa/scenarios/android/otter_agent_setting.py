"""Android, OTTER-F9 (the agent turns it off and on): the agent sets relay.otter false: the otter leaves and the change
bulletin «Агент: Плавающая выдра → Выкл · Отменить» shows; Undo brings it back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import OTTER, chat_list, ensure_on, expect, otter, place_top_right, setting, ui  # noqa: E402

META = {
    "id": "android/otter-agent-setting",
    "title": "Android: the agent turns the otter off; the change bulletin's Undo brings it back",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F9"],
    "tags": ["android", "otter", "agent-control"],
    "platforms": ["android"],
}

UNDO = ("Undo", "Отменить", "ОТМЕНИТЬ", "UNDO")


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    q.flow_begin("OTTER-F9", "the agent sets relay.otter false: the otter leaves, the change bulletin shows")
    out = ui(q, "ui_settings_set", id="relay.otter", value=False)
    expect(q, out.get("ok") and out.get("toast") is True, "set failed or no bulletin: %s" % out)
    # One frame for the bulletin's text and Undo: it is up for a few seconds only.
    texts = q.frame_texts(q.shot("agent-turned-off", settle=0.8))
    undo = [t for t in texts if any(w in t.label for w in UNDO)]
    expect(q, any("Floating Otter" in t.label or "Плавающая выдра" in t.label for t in texts) and bool(undo),
           "no change bulletin with Undo")
    expect(q, not q.find(id=OTTER), "the otter is still up after the agent turned it off")
    q.not_see(("Floating Otter", "Плавающая выдра"), timeout=8, ocr="only")
    expect(q, setting(q, "relay.otter") is False, "the setting does not read off")
    q.step("The agent turns it on again (setup), then off once more; Undo on the bulletin brings it back")
    ui(q, "ui_settings_set", id="relay.otter", value=True)
    q.not_see(("Floating Otter", "Плавающая выдра"), timeout=8, ocr="only")
    expect(q, otter(q, timeout=4) is not None, "no otter after the agent turned it on")
    ui(q, "ui_settings_set", id="relay.otter", value=False)
    # The bulletin is up for 5 s, less than a slow OCR pass: tap where Undo was drawn the first time.
    time.sleep(1.0)   # it slides in
    q.tap_xy(undo[0].cx, undo[0].cy, "Undo on the bulletin")
    time.sleep(1.5)
    expect(q, setting(q, "relay.otter") is True, "Undo did not turn the otter back on")
    expect(q, otter(q, timeout=6) is not None, "no otter after Undo")
    q.shot("undo")
