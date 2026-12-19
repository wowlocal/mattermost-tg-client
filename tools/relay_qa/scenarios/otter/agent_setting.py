"""OTTER-F9: the agent sets `relay.otter` false → the otter leaves and agent control's change toast shows → «Отменить» →
the otter is back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "agent-control"))
from _ac_common import hold  # noqa: E402
from _qa_common import toast_sees  # noqa: E402
from _otter_common import H, OTTER, expect, otter, otter_state, reset, to_root, ui  # noqa: E402

META = {"id": "otter/agent-setting", "title": "The agent turns the otter off; Undo brings it back",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F9"], "tags": ["otter", "agent-control"],
        "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    otter(q)
    hold(q, True)
    q.flow_begin("OTTER-F9", "the agent's relay.otter false, then Undo")
    out = ui(q, "ui_settings_set", id="relay.otter", value=False)
    expect(q, out.get("ok") is True, "ui_settings_set relay.otter failed: %r" % out)
    q.not_see(id=OTTER, timeout=3)
    # The toast wraps «Плавающая / выдра → Выкл» in the iPad's narrow list column: read it joined.
    toast_sees(q, q.L("Floating Otter", "Плавающая выдра"), timeout=6)
    q.shot("agent-turned-off")
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(1.5)
    otter(q)
    expect(q, otter_state(q).get("enabled") is True, "the setting is not back on after Undo")
    q.shot("undone")
    hold(q, False)
