"""VOICE-F1: call the voice bot like a person: its profile has Call (no Video), the call rings and the bot answers by
itself, the in-call screen shows the bot as the peer with Telegram's controls, End ends it, and the DM gets the call
record plus a collapsed transcript (docs/relay-agent-voice.md).

Needs the voice worker running on the mini (tmux -L relay-agent-voice) and the stand-ins on Mojo; the lane's person
(voice-ios) has a DM with the bot. The simulator's microphone carries no speech here (the transcript then holds the
agent's greeting only); VOICE-F2 drives speech with RELAY_DEBUG_CALLS_MIC_FILE outside the runner."""
import time

META = {
    "id": "voice/call-voice-bot",
    "title": "Call the voice bot from its profile: rings, the bot answers, End, transcript in the DM",
    "spec": "docs/relay-agent-voice.md",
    "flows": ["VOICE-F1"],
    "tags": ["voice", "calls"],
    "surfaces": ["peer-info-call", "private-call-screen", "voice-transcript"],
}

BOT = "Agent Browser"


def run(q):
    q.see(("Chats", "Чаты"), exact=True, timeout=15)
    q.step("Open the DM with %s, then its profile from the chat header" % BOT)
    q.tap(BOT)
    q.see(("Voice message", "Голосовое сообщение"), timeout=10)
    q.tap(BOT, index=0)  # the header title opens the profile
    q.see(("Call", "Позвонить", "Звонок"), timeout=8)
    q.not_see(("Video", "Видео"), timeout=2)
    q.shot("voice-bot-profile")
    q.step("Call: the call screen opens with the bot as the peer, and the bot answers by itself")
    q.tap(("Call", "Позвонить", "Звонок"))
    q.see(BOT, timeout=8)
    q.shot("voice-call-start")
    # an answered Telegram call shows its duration (00:0x); ringing shows a status word instead
    deadline = time.time() + 20
    answered = None
    while time.time() < deadline and not answered:
        answered = q.find("00:0", ocr="only") or q.find("00:1", ocr="only")
        time.sleep(0.5)
    q.check(bool(answered), "the bot answered (the call shows its duration)")
    q.shot("voice-call-active")
    q.not_see(("Video", "Видео"), timeout=1)
    time.sleep(4)
    q.step("End the call")
    q.tap(("End", "Завершить", "Отбой"))
    q.step("Back in the DM: the call record and the transcript")
    q.see(("Call transcript", "Расшифровка звонка"), timeout=20)
    q.shot("voice-transcript")
