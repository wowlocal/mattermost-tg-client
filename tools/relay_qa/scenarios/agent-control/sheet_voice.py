"""AC-ANY-F4: in the agent's sheet the person holds the mic, records, releases → the voice message is in the topic
(Telegram's own recorder). On Mojo's simulators Relay aborts in CoreAudio when recording starts («Initialize: RPC
timeout. Apparently deadlocked»), in any chat: an environment limit, recorded as such in the QA report."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import close_bar_if_any, close_sheet, expect, mine_since, now_ms, open_sheet, to_root  # noqa: E402

META = {
    "id": "agent-control/sheet-voice",
    "title": "Voice message from the agent's sheet",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-ANY-F4"],
    "tags": ["agent-control", "sheet"],
    "surfaces": ["relay-agent-sheet"],
}


def run(q):
    # The debug build's fake microphone (RelayDebugVoice.swift): a simulator on a host without microphone access for
    # Simulator aborts in CoreAudio (`AURemoteIO::Initialize` RPC timeout) as soon as Telegram's recorder opens the
    # audio unit, in any chat. The flow under test is the sheet's, not the Mac's microphone.
    q.setup("fake-mic", tone="20")
    try:
        _run(q)
    finally:
        q.setup("fake-mic", off="1")


def _run(q):
    to_root(q, "chats")
    close_bar_if_any(q)
    open_sheet(q)
    t0 = now_ms()
    q.flow_begin("AC-ANY-F4", "hold the mic for 3 s and release")
    mic = q.see(q.L("Voice Message", "Голосовое сообщение"), type="Button", timeout=5)
    q.d.op("tap", x=mic.cx, y=mic.cy, hold=3.0)
    q.real_inputs += 1
    q.log("HOLD the mic 3 s")
    time.sleep(3.0)
    q.see(id="relay-agent-sheet", timeout=5)  # Relay still running, the sheet still up
    q.shot("voice-sent")
    voice = [p for p in mine_since(q, t0 - 2000) if p.get("file_ids")]
    expect(q, bool(voice), "no voice message reached the topic")
    close_sheet(q)
