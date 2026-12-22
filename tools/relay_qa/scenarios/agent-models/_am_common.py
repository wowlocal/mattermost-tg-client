"""Shared steps of the agent-models flows (docs/relay-agent-models.md). Real input only; the bot's side is the real dev
bot relaybrowser (mmdev bot agent-browser). Files starting with _ are not scenarios."""
import time

BOT = "Agent Browser"
MODEL = "GigaChat 4 708B"
PROVIDER = "Cloud.ru"


def hold(q, on=True):
    q.setup("agent-control", do="hold", on="1" if on else "0")


def scroll_clear_of_tab_bar(q, label, **kw):
    """Scrolls the settings list until the row stands above the floating tab bar (a row under it is in the tree, and a
    tap there lands on the bar)."""
    q.screen()
    for _ in range(8):
        rows = q.find(label, **kw)
        if rows and rows[0].cy < q.screen_h - 160:
            return
        q.swipe("up", distance=0.25)


def open_model_page(q):
    """Settings › Ход работы агентов › Агент: the dev bot is the agent, then «Модель агента»."""
    q.launch(settle=5.0)
    for _ in range(4):
        if q.find(q.L("Settings", "Настройки"), ocr="only", below=q.screen()[0].h - 160 if q.screen() else 700):
            break
        q.back()
    q.tap_text(q.L("Settings", "Настройки"), below=700)
    time.sleep(1.2)
    scroll_clear_of_tab_bar(q, q.L("Agent Progress", "Ход работы агентов"))
    q.tap(q.L("Agent Progress", "Ход работы агентов"))
    time.sleep(1.0)
    scroll_clear_of_tab_bar(q, q.L("Agent", "Агент"), exact=True)
    q.tap(q.L("Agent", "Агент"), exact=True)
    time.sleep(1.2)
    q.tap(BOT)                       # this bot is the agent («Агент» page's checkmark row)
    time.sleep(1.0)
    q.tap(q.L("Agent Model", "Модель агента"))
    q.see(q.L("CHATGPT OR CODEX SUBSCRIPTION", "CHATGPT OR CODEX SUBSCRIPTION"), timeout=30)
    # The agent's own providers come right after the current one: bring the first model and the heading over it on screen
    # (short swipes: the list flies past them on a longer one).
    for _ in range(14):
        rows = q.find(MODEL)
        if rows and 240 < rows[0].cy < q.screen_h - 160:
            break
        q.swipe("down" if rows and rows[0].cy <= 240 else "up", distance=0.18)
    q.see(PROVIDER.upper(), timeout=5)
    time.sleep(0.8)
