"""Shared steps for chat-with-bots scenarios (files starting with _ are not scenarios)."""

BOT = "Agent Browser"  # the dev bot `agent-browser` (Hermes profile relaybrowser, reply mode flat) on mmdev


def open_bot_dm(q, name=BOT):
    q.step("Open the DM with %s from the chat list" % name)
    q.see(("Chats", "Чаты"), exact=True, timeout=15)
    q.tap(name)
    q.see(("Voice message", "Голосовое сообщение"), timeout=10)


def focus_composer(q):
    """The text field is not in the accessibility tree (Telegram's input): touch it left of the microphone."""
    mic = q.find(("Voice message", "Голосовое сообщение"))
    q.check(bool(mic), "the composer's microphone is on screen")
    # Just left of the microphone: with the Apps pill (a bot with apps) and the clip the field starts ~210 pt in, so a
    # point 150 pt left of the microphone landed on the clip in Russian
    q.tap_xy(mic[0].cx - 80, mic[0].cy, "the composer's text field")
