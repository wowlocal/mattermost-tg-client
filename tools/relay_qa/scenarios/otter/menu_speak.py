"""rc-4 (one agent entry at a time): with the otter on there is no round agent button by the tab bar, so its «hold to
speak» moves to the otter's long-press menu: «Сказать голосом» opens the agent's sheet with Telegram's voice recorder
running, locked (as after the slide up), so the person speaks and sends or cancels with the recorder's own controls.

Flow: the chat list → long-press the otter → «Сказать голосом» → the sheet is up and the recorder runs (its timer, its
«Отмена») → «Отмена» → no voice message was sent; the sheet stays.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "agent-control"))
from _otter_common import H, OTTER, expect, menu_open, reset, to_root  # noqa: E402
from _qa_common import close_sheet, mine_since, now_ms  # noqa: E402

META = {"id": "otter/menu-speak", "title": "The otter's menu «Сказать голосом» opens the agent's sheet recording",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F8"], "tags": ["otter", "agent-control"], "surfaces": [OTTER]}


def run(q):
    # The debug build's fake microphone (as agent-control/sheet-voice): Mojo's simulators abort in CoreAudio otherwise.
    q.setup("fake-mic", tone="20")
    try:
        _run(q)
    finally:
        q.setup("fake-mic", off="1")


def _run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    t0 = now_ms()
    q.flow_begin("OTTER-F8", "the otter's menu: «Сказать голосом»")
    menu_open(q)
    q.see(q.L("Speak", "Сказать голосом"), ocr="only", timeout=4)
    q.shot("menu-with-speak")
    q.tap_text(q.L("Speak", "Сказать голосом"))
    q.see(id="relay-agent-sheet", timeout=8)
    time.sleep(1.5)
    # Telegram's locked recorder: the running timer and its «Отмена» in the input panel.
    cancel = q.wait_for(q.L("Cancel", "Отмена"), ocr="only", timeout=6, below=q.screen_h * 0.6)
    expect(q, bool(cancel), "the sheet opened without the voice recorder running (no «Отмена» in the input panel)")
    q.shot("sheet-recording")
    q.tap_xy(cancel[-1].cx, cancel[-1].cy, "the recorder's «Отмена»")
    time.sleep(1.5)
    q.see(id="relay-agent-sheet", timeout=4)
    voice = [p for p in mine_since(q, t0 - 2000) if p.get("file_ids")]
    expect(q, not voice, "a voice message was sent after «Отмена»")
    close_sheet(q)
    q.see(id=OTTER, timeout=6)
