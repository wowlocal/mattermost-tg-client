"""VOICE-F1: call the voice bot like a person: its profile has Call (no Video), the call rings and the bot answers by
itself, the in-call screen shows the bot as the peer with Telegram's controls (no video button), End ends it, and the
DM gets the call record plus a collapsed transcript (docs/relay-agent-voice.md).

Needs the voice worker running on the mini (tmux -L relay-agent-voice) and the stand-ins on Mojo; the lane's person
(voice-ios) has a DM with the bot. The simulator's microphone carries no speech here (the transcript then holds the
agent's greeting only); VOICE-F2 drives speech with RELAY_DEBUG_CALLS_MIC_FILE outside the runner.

The call screen is read through its accessibility ids (`relay-call-status` holds "Ringing…" or the duration,
`relay-call-speaker`/`-microphone`/`-end`/`-video`), never OCR: Vision OCR is not reliable on the Mojo simulators."""
import re
import time

META = {
    "id": "voice/call-voice-bot",
    "title": "Call the voice bot from its profile: rings, the bot answers, End, transcript in the DM",
    "spec": "docs/relay-agent-voice.md",
    "flows": ["VOICE-F1"],
    "tags": ["voice", "calls"],
    "surfaces": ["peer-info-call", "private-call-screen", "voice-transcript"],
    # A call with the simulator's real audio device can stall coreaudiod on Mojo: the app runs without one (debug
    # builds read the switch from the launch arguments too, RelayCallSupport.swift).
    "launch_args": ["-RELAY_DEBUG_CALLS_NO_AUDIO_DEVICE", "1"],
}

BOT = "Agent Browser"
DURATION = re.compile(r"^\d+:\d\d$")


def _last_message(q):
    """The newest message in the open chat (the lowest bubble above the composer): its label and value."""
    composer = q.find(("Voice message", "Голосовое сообщение"))
    limit = composer[0].y if composer else q.screen_h
    bubbles = [e for e in q.screen() if e.type == "GenericElement" and e.value and e.cy < limit and e.w > 150]
    if not bubbles:
        return None
    last = max(bubbles, key=lambda e: e.cy)
    return "%s | %s" % (last.label, last.value)


def _status(q):
    found = q.find(id="relay-call-status")
    return found[0].label if found else None


def run(q):
    # From wherever the previous run left the app (profile, chat) back to the chat list: the list has the tab bar's
    # agent button (the tab titles are not in the accessibility tree).
    for _ in range(2):
        if q.find(id="relay-agent-entry-tabbar"):
            break
        q.back()
        time.sleep(1)
    q.see(id="relay-agent-entry-tabbar", timeout=15)
    q.see(("Search", "Поиск"), exact=True, ocr=False)
    q.step("Open the DM with %s, then its profile from the chat header" % BOT)
    # The chat row (not the agent button or the otter, which carry the bot's name too).
    q.tap(BOT, type="GenericElement")
    q.see(("Voice message", "Голосовое сообщение"), timeout=10, ocr=False)
    before = _last_message(q)
    q.tap(BOT, type="Group")  # the header title opens the profile
    q.see(("Call", "Звонок"), exact=True, type="Button", timeout=8, ocr=False)
    q.not_see(("Video", "Видео"), type="Button", ocr=False)
    q.shot("voice-bot-profile")

    q.step("Call: the call screen opens with Telegram's controls, and the bot answers by itself")
    q.tap(("Call", "Звонок"), exact=True, type="Button")
    q.see(id="relay-call-end", timeout=10)
    q.see(id="relay-call-microphone", timeout=2)
    q.see(id="relay-call-speaker", timeout=2)
    q.shot("voice-call-start")
    statuses = []
    deadline = time.time() + 25
    answered = None
    while time.time() < deadline and not answered:
        status = _status(q)
        if status and (not statuses or statuses[-1] != status):
            statuses.append(status)
        if status and DURATION.match(status.strip()):
            answered = status
        time.sleep(0.5)
    q.log("STATUSES %s" % " → ".join(statuses))
    q.check(bool(answered), "the bot answered (the call shows its duration, got %r)" % (statuses[-1:] or [None]))
    q.shot("voice-call-active")
    q.not_see(id="relay-call-video", timeout=1)
    time.sleep(4)

    q.step("End the call")
    q.tap(id="relay-call-end")
    q.not_see(id="relay-call-end", timeout=6)
    q.step("Back in the DM (the call ends on the profile it started from): the call record and the transcript")
    q.back()
    q.see(("Voice message", "Голосовое сообщение"), timeout=10, ocr=False)
    # This call's transcript is the newest message (after its call record), not an earlier call's.
    deadline = time.time() + 30
    newest = _last_message(q)
    while time.time() < deadline and not (newest and newest != before and q.L("Call transcript", "Расшифровка звонка") in newest):
        time.sleep(1)
        newest = _last_message(q)
    q.check(bool(newest) and newest != before and q.L("Call transcript", "Расшифровка звонка") in newest,
            "a new transcript is the newest message (%r)" % (newest or "")[:80])
    q.shot("voice-transcript")
