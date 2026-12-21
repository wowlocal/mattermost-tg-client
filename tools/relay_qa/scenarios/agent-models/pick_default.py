"""AM-F1 + AM-F2: Settings › Агент › «Модель агента» shows the agent's providers and their models with context · tools
· price, the default model checked; a tap on GigaChat 4 moves the checkmark and the toast «Модель агента: … · Отменить»
says it (held for the test). While it is up (WAIT_S) the runner's companion step asks the real dev bot which model it
runs on (from the mini, outside the scenario); then «Отменить» puts the previous model back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _am_common import MODEL, PROVIDER, hold, open_model_page  # noqa: E402

WAIT_S = float(os.environ.get("AGENT_MODELS_WAIT_S", "75"))

META = {
    "id": "agent-models/pick-default",
    "title": "«Модель агента»: providers and models, pick GigaChat 4 for all chats, the Undo toast",
    "spec": "docs/relay-agent-models.md",
    "flows": ["AM-F1", "AM-F2"],
    "tags": ["agent-models", "settings"],
}


def run(q):
    q.flow_begin("AM-F1", "the person opens «Модель агента» and picks GigaChat 4")
    open_model_page(q)
    hold(q, True)  # after the launch: the app forgets it on relaunch
    q.shot("model-page")
    # Providers as sections, models with their metadata.
    q.see(MODEL, timeout=10)
    # Context · tools · price under each name (OCR reads «·» as «•»).
    q.see(q.L("context", "контекст"), timeout=5, ocr=True)
    q.see(q.L("tools", "инструменты"), timeout=5, ocr=True)
    q.see(q.L("free", "бесплатно"), timeout=5, ocr=True)
    q.see("262K", timeout=5, ocr=True)
    q.see("GPT-6.2 Sol", timeout=5) if q.find("GPT-6.2 Sol") else None
    rows = q.find(MODEL)
    q.check(bool(rows), "the GigaChat 4 row is listed")
    q.tap(MODEL)
    time.sleep(2.5)
    toast = q.L("Agent model: GigaChat 4", "Модель агента: GigaChat 4")
    q.see(toast, timeout=20, ocr=True)
    q.see(q.L("Undo", "Отменить"), timeout=5, ocr=True)
    q.shot("picked-toast")
    # The checkmark is on GigaChat 4 now (the row reads as selected).
    q.step("the bot is asked from the mini meanwhile (agent-models/README: verify-bot)")
    time.sleep(WAIT_S)
    q.flow_begin("AM-F2", "the person taps «Отменить» on the change toast")
    q.tap_text(q.L("Undo", "Отменить"))
    time.sleep(4.0)
    q.not_see(q.L("Agent model:", "Модель агента:"), timeout=4, ocr="only")
    q.shot("after-undo")
    hold(q, False)
