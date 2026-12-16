"""Shared steps for chat-with-bots scenarios (files starting with _ are not scenarios)."""
import time

BOT = "Agent Browser"  # the dev bot `agent-browser` (Hermes profile relaybrowser, reply mode flat) on mmdev


def open_bot_dm(q, name=BOT):
    q.step("Open the DM with %s from the chat list" % name)
    q.see(("Chats", "Чаты"), exact=True, timeout=15)
    q.tap(name)
    # A person who never wrote to the bot sees Telegram's «Старт» instead of the composer (rc-2: the rc2-ipad lane's
    # person); they tap it, as a person does.
    for _ in range(10):
        if q.find(("Voice message", "Голосовое сообщение")):
            break
        start = q.find(("Start", "Старт"), exact=True, ocr="only")
        if start:
            q.tap_xy(start[-1].cx, start[-1].cy, "Telegram's «Старт» (the person's first message to the bot)")
            time.sleep(2.0)
            break
        time.sleep(1.0)
    q.see(("Voice message", "Голосовое сообщение"), timeout=10)


def focus_composer(q):
    """The text field is not in the accessibility tree (Telegram's input): touch it left of the microphone."""
    mic = q.find(("Voice message", "Голосовое сообщение"))
    q.check(bool(mic), "the composer's microphone is on screen")
    # Just left of the microphone: with the Apps pill (a bot with apps) and the clip the field starts ~210 pt in, so a
    # point 150 pt left of the microphone landed on the clip in Russian
    q.tap_xy(mic[0].cx - 80, mic[0].cy, "the composer's text field")


def tap_search(q):
    """The chat list's search field. The iPad's list (the left column) keeps it scrolled away until the list is pulled
    down, as a person does there; the phone's list shows it."""
    for attempt in range(3):
        if q.find(("Search", "Поиск"), ocr="only"):
            break
        q.swipe("down", at=(0.12, 0.3), distance=0.25)
        time.sleep(0.8)
    q.tap_text(("Search", "Поиск"))
