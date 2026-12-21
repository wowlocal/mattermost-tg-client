"""AM-F2: «Отменить» on the held toast → the previous default model is checked again (the server side checks that
config.yaml is byte-identical to before the pick)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _am_common import MODEL, PROVIDER, hold  # noqa: E402

META = {
    "id": "agent-models/undo-default",
    "title": "«Модель агента»: Undo on the toast puts the previous model back",
    "spec": "docs/relay-agent-models.md",
    "flows": ["AM-F2"],
    "tags": ["agent-models", "settings"],
}


def run(q):
    q.flow_begin("AM-F2", "the person taps «Отменить» on the change toast")
    q.see(q.L("Agent model: %s · %s" % (MODEL, PROVIDER), "Модель агента: %s · %s" % (MODEL, PROVIDER)), timeout=10, ocr=True)
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(4.0)
    q.not_see(q.L("Agent model:", "Модель агента:"), timeout=4, ocr="only")
    q.shot("after-undo")
    hold(q, False)
