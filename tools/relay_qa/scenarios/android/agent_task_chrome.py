"""Android: a real bot task from the DM — the agent chrome speaks the app's language and ends when the bot is done.

rc-1 QA (seam chat ↔ browser on Android). The person (English app) asks the dev bot for a small task in its DM.
Found on 9dc368777: the consent card («Agent Browser хочет пользоваться вашим браузером … Не разрешать / Разрешить»),
the floating pill («127.0.0.1:8895 · Работаю…» beside an English «Awake») and the dock («Открываю 127.0.0.1») are
Russian in the English app; and after the bot has answered («✓ 6 steps · 1 min» and its reply), the pill keeps saying
«Думаю над…» and the dock «Открываю 127.0.0.1» with ■ Stop, minutes later.

Costs one real-model turn (10–60 s): tagged `agent`, not smoke.
"""
META = {
    "id": "android/agent-task-chrome",
    "title": "Android bot task: agent chrome in the app's language, idle after the answer",
    "flows": ["SEAM-A1"],
    "tags": ["android", "browser", "chat", "agent", "regression"],
    "bugs": ["BROW-040", "BROW-041"],  # both fixed in Android 1c4cbfc29
    "platforms": ["android"],
}

# The consent card and the floating pill (the chat's progress block is android/agent-progress-language)
RU_WORDS = ("Работаю", "Думаю", "хочет пользоваться", "Разрешить", "Не разрешать", "Ждёт")
EN_WORDS = ("Working", "Thinking", "wants to use your browser", "Don't allow", "Awake", "Waiting")
BUSY = ("Working", "Thinking", "Работаю", "Думаю")


def run(q):
    q.flow_begin("SEAM-A1", "a bot task from the DM")
    q.see(("All Chats", "Все чаты"), timeout=20)
    english = bool(q.find("All Chats"))
    other = RU_WORDS if english else EN_WORDS   # Relay's agent words in the other language than the app's
    q.step("Open the bot's DM")
    q.tap_text("Agent Browser", index=0)   # chat rows are drawn, not in the uiautomator tree
    q.see(("Message", "Сообщение"), exact=True, ocr=False, timeout=10)
    q.step("Ask for a small browser task and send it")
    q.tap(("Message", "Сообщение"), exact=True)
    q.type("Open http://127.0.0.1:8895/long.html and tell me the page title in one line. Do not click anything.")
    send = q.wait_for(("Send", "Отправить"), exact=True, timeout=5)
    q.check(bool(send), "the composer shows Send")
    e = send[0]
    q.tap_xy(e.x + e.w * 0.8, e.cy, "Send: its uiautomator bounds start left of the drawn arrow")
    # The consent card the first time the bot uses the browser (later tasks of an allowed bot skip it)
    found = q.wait_for(("Allow", "Разрешить"), timeout=45, ocr="only")
    if found:
        q.shot("consent")
        q.not_see(other, timeout=1, ocr="only")
        q.tap_text(("Allow", "Разрешить"), exact=True)
    q.step("Wait for the bot's answer: the page's title «Длинная страница»")
    q.see(("Длинная страница", "Long page"), timeout=120, ocr="only")
    q.shot("answered")
    q.step("The bot is done: the agent chrome must not say it is still working, and must not speak Russian")
    import time
    time.sleep(8)
    q.not_see(other, timeout=2, ocr="only")
    q.not_see(BUSY, timeout=1, ocr="only")
    q.shot("after-answer")
