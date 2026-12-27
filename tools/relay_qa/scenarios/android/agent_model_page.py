"""Android: Settings > Agent > «Модель агента» opens the agent's models (or its plain error state) and goes back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import ensure_login  # noqa: E402
from _android_ac import ui  # noqa: E402

META = {
    "id": "android/agent-model-page",
    "title": "Android: the agent's model page opens from the Agent settings and closes",
    "spec": "docs/relay-agent-models.md",
    "flows": [],
    "tags": ["android", "agent-models"],
    "platforms": ["android"],
}
ROW = ("Модель агента", "Agent Model", "Agent model")


def run(q):
    ensure_login(q)
    q.tap(id="relay-otter", hold=1.0)
    q.tap(("Настройки", "Settings"), exact=True, ocr="only")
    time.sleep(2)
    q.shot("agent-settings")
    q.not_see(("Круглая кнопка слева", "The round button left"), ocr="only", timeout=1)
    q.tap_text(ROW)
    time.sleep(8)
    q.shot("model-page")
    q.see(ROW, ocr="only", timeout=3)
    q.key("back")
    time.sleep(1.5)
    q.see(("Плавающая выдра", "Floating Otter"), ocr="only", timeout=5)
