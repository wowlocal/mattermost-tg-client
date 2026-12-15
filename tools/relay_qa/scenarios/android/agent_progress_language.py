"""Android: the chat's agent progress block speaks the app's language (rc-1 QA, Russian interface).

Found on relay-rc-1 1c4cbfc29 (Russian app, after BROW-040's fix): in the bot's DM the progress block of a task reads
«🌐 Opening 127.0.0.1…» while it runs and «✓ 1 step · 36 s» when done, in English, between Russian chrome («Сообщение»,
«в сети», the pill «Ждёт»). Needs a task in the DM's history (android/agent-task-chrome leaves one).
"""
META = {
    "id": "android/agent-progress-language",
    "title": "Android agent progress block in the app's language",
    "flows": ["SEAM-A1"],
    "tags": ["android", "chat", "regression"],
    "bugs": ["CHAT-024"],
    "platforms": ["android"],
}


def run(q):
    q.flow_begin("SEAM-A1", "the bot DM's progress blocks")
    q.see(("All Chats", "Все чаты"), timeout=20)
    russian = bool(q.find("Все чаты"))
    q.step("Open the bot's DM")
    q.tap_text("Agent Browser", index=0)
    q.see(("Message", "Сообщение"), exact=True, ocr=False, timeout=10)
    q.see(("step", "шаг"), ocr="only", timeout=8)     # a finished task's «✓ N steps · M s» line
    q.shot("progress-block")
    # The newest task's line (the list ends with it; older blocks may keep the language they were made in)
    lines = [t for t in q.d.texts() if "step" in t.label or "шаг" in t.label]
    last = max(lines, key=lambda t: t.y)
    q.check(("шаг" in last.label) == russian,
            "the newest progress line is in the app's language (%s app): %r" % ("Russian" if russian else "English", last.label))
