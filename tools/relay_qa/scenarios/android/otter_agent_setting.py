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
    expect(q, not q.find(id=OTTER), "the otter is still up after the agent turned it off")
    q.see(("Floating Otter", "Плавающая выдра"), timeout=3, ocr="only")
    q.shot("agent-turned-off")
    q.not_see(("Floating Otter", "Плавающая выдра"), timeout=8, ocr="only")
    expect(q, setting(q, "relay.otter") is False, "the setting does not read off")
    q.step("The agent turns it on again (setup), then off once more; Undo on the bulletin brings it back")
    ui(q, "ui_settings_set", id="relay.otter", value=True)
    q.not_see(("Floating Otter", "Плавающая выдра"), timeout=8, ocr="only")
    expect(q, otter(q, timeout=4) is not None, "no otter after the agent turned it on")
    ui(q, "ui_settings_set", id="relay.otter", value=False)
    q.tap(UNDO, ocr="only", timeout=3)  # the bulletin is up for 5 s: Undo first, then look
    time.sleep(1.5)
    expect(q, setting(q, "relay.otter") is True, "Undo did not turn the otter back on")
    expect(q, otter(q, timeout=6) is not None, "no otter after Undo")
    q.shot("undo")
