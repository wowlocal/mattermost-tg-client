"""Shared steps of the agent-models flows (docs/relay-agent-models.md). Real input only; the bot's side is the real dev
bot relaybrowser (mmdev bot agent-browser). Files starting with _ are not scenarios."""
import time

BOT = "Agent Browser"
MODEL = "GigaChat 4 708B"
PROVIDER = "Cloud.ru"


def hold(q, on=True):
    q.setup("agent-control", do="hold", on="1" if on else "0")


def open_model_page(q):
    """Settings › Ход работы агентов › Агент: the dev bot is the agent, then «Модель агента»."""
    q.launch(settle=5.0)
    for _ in range(4):
        if q.find(q.L("Settings", "Настройки"), ocr="only", below=q.screen()[0].h - 160 if q.screen() else 700):
            break
        q.back()
    q.tap_text(q.L("Settings", "Настройки"), below=700)
    time.sleep(1.2)
    for _ in range(6):
        if q.find(q.L("Agent Progress", "Ход работы агентов")):
            break
        q.swipe("up", distance=0.35)
    q.tap(q.L("Agent Progress", "Ход работы агентов"))
    time.sleep(1.0)
    for _ in range(6):
        if q.find(q.L("Agent", "Агент"), exact=True):
            break
        q.swipe("up", distance=0.35)
    q.tap(q.L("Agent", "Агент"), exact=True)
    time.sleep(1.2)
    q.tap(BOT)                       # this bot is the agent («Агент» page's checkmark row)
    time.sleep(1.0)
    q.tap(q.L("Agent Model", "Модель агента"))
    q.see(q.L("CHATGPT OR CODEX SUBSCRIPTION", "CHATGPT OR CODEX SUBSCRIPTION"), timeout=30)
    # The agent's own providers come right after the current one.
    for _ in range(8):
        if q.find(MODEL) and q.find(MODEL)[0].cy < (q.screen_h if hasattr(q, "screen_h") else 800) - 120:
            break
        q.swipe("up", distance=0.4)
    q.see(PROVIDER.upper(), timeout=5)
    time.sleep(0.8)
