"""Android, rc-4.1: Settings search finds «Модель агента» by «GigaChat» and «provider», and opens the page
Settings › Ход работы агентов › Агент has (docs/relay-agent-models.md, AM-F6)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import ensure_login  # noqa: E402

META = {
    "id": "android/agent-model-search",
    "title": "Android: Settings search finds the agent's model page, also by its synonyms",
    "spec": "docs/relay-agent-models.md",
    "flows": ["AM-F6"],
    "tags": ["android", "agent-models", "settings"],
    "platforms": ["android"],
}
ROW = ("Модель агента", "Agent Model")


def run(q):
    ensure_login(q)
    q.flow_begin("AM-F6", "Settings search → the agent's model page")
    for word in ("GigaChat", "provider"):
        q.launch()
        time.sleep(4)
        q.screen()
        q.tap_text(("Настройки", "Settings"), below=q.screen_h * 0.85, timeout=10)
        time.sleep(2)
        q.tap(("Поиск", "Search"), timeout=10)
        time.sleep(1)
        q.type(word)
        q.see(ROW, ocr="only", timeout=8)
        q.shot("search-" + ("gigachat" if word == "GigaChat" else "provider"))
        q.tap_text(ROW)
        time.sleep(3)
        q.check(not q.find("Ход работы агентов", ocr="only") and bool(q.find(ROW, ocr="only")), "the page opened from «%s»" % word)
        q.shot("page-" + ("gigachat" if word == "GigaChat" else "provider"))
