"""Android, rc-3 QA (final QA of 6c64af8b5): the person has a page of their own minimized in Telegram's web-tabs strip
at the bottom; the agent starts a task and the person watches its page from the floating pill. The agent's dock under
the page (⌄ «Свернуть», ✋ «Взять управление», ■ «Стоп») is drawn under the person's minimized strip: only the strip
(«✕ Длинная страница ⌃») shows, and the dock's buttons are not reachable. Without a minimized tab of the person's the
dock shows as designed (browser/android-sheet-minimize-agent-scrolled).

Flow: Apps → Browser → the long page → header ⌄ (the person's tab goes to the strip) → the bot opens a task → the pill →
the agent's page → still true: the dock's ⌄, ✋ and ■ are on screen and nothing of the strip covers them.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_sheet_common import BAR, FIRST, HEADER, PILL, URL, bot, end_task  # noqa: E402

META = {
    "id": "browser/android-agent-dock-over-minimized-tab",
    "title": "Android: the agent's dock is not covered by the person's minimized web tab",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F12"],
    "tags": ["android", "browser", "agent", "regression"],
    "bugs": ["BROW-076"],
    "surfaces": ["relay-browser-minimize"],
    "platforms": ["android"],
}

TASK = "qa-dock-under-strip"
TITLE = "QA"


def overlap(a, b):
    w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
    h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
    return max(0.0, w) * max(0.0, h)


def run(q):
    q.see(("All Chats", "Все чаты"), timeout=20)
    q.step("Open the person's own browser: Apps → Browser, the long page")
    q.tap(("Apps", "Приложения"))   # its label carries the new-apps count («Приложения, новых или обновлённых: 1»)
    q.tap_text(("Browser", "Браузер"), exact=True, timeout=8)
    time.sleep(1.5)
    q.tap_xy(HEADER[0], HEADER[1], "the browser's title (Telegram's WebActionBar opens the address field)")
    q.type(URL)
    q.key("return")
    q.see(FIRST, ocr="only", exact=True, timeout=15)
    q.step("Minimize the person's page with the header's ⌄: it goes to Telegram's web-tabs strip")
    q.tap(("Minimize", "Свернуть"), exact=True)
    q.see(("Web tabs", "Веб-вкладки"), timeout=8)
    q.shot("own-tab-minimized")

    q.flow_begin("UI4-F12", "watch the agent's page while a tab of the person's is minimized")
    q.step("The bot opens the long page as a task (the bot's turn)")
    opened = q.seed("agent_command", action="open", url=URL, task=TASK, title=TITLE, timeout_ms=120000)
    if q.wait_for(("Allow Browser", "Разрешить доступ"), ocr="only", timeout=20):
        time.sleep(0.8)
        q.tap_text(("Allow", "Разрешить"), exact=True)
    view = q.seed("agent_result", id=opened["id"], wait=40)
    q.check(view.get("state") == "done" and (view.get("result") or {}).get("ok"), "the bot's open answers ok: %r" % view)
    q.step("Watch the agent's page: its floating pill")
    q.tap_text(PILL, timeout=15)
    q.see(BAR, ocr=False, timeout=15)
    time.sleep(1.5)
    q.shot("watching-with-own-tab-minimized")
    # Still true: the dock's own buttons are there, and the person's strip does not lie over the dock.
    q.see(id="relay-browser-minimize", timeout=6)
    q.see(("Take over", "Взять управление"), timeout=4)
    q.see(("Stop", "Стоп"), exact=True, timeout=4)
    dock = q.find(BAR)[0]
    strip = [e for e in q.screen() if (e.label or "").startswith(("Open, ", "Открыть, ", "Close, ", "Закрыть, "))
             and e.h > 0 and e.y + e.h > dock.y]
    q.check(not any(overlap(s, dock) > 0 for s in strip),
            "the person's minimized tab does not cover the agent's dock: %r" % [repr(s) for s in strip])
    q.tap(id="relay-browser-minimize", settle=1.5)
    q.not_see(BAR, ocr=False, timeout=5)
    got = bot(q, "status")
    q.log("status after the minimize: %r" % got)
    end_task(q)
