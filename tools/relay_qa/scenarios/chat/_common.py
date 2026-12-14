"""Shared steps for chat-with-bots scenarios (files starting with _ are not scenarios)."""

BOT = "Agent Browser"  # the dev bot `agent-browser` (Hermes profile relaybrowser, reply mode flat) on mmdev


def open_bot_dm(q, name=BOT):
    q.step("Open the DM with %s from the chat list" % name)
    q.see(("Chats", "Чаты"), exact=True, timeout=15)
    q.tap(name)
    q.see(("Message", "Сообщение"), timeout=10)


def focus_composer(q):
    q.tap(("Message", "Сообщение"), exact=True)
