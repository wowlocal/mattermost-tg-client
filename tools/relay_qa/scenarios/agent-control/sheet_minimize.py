"""AC-ANY-F1, AC-ANY-F3: the agent's sheet opens from the otter (rc-4: the only agent entry) over the chat list, minimizes into Telegram's
bar on swipe down, the bar is on other screens, comes back on tap and after a relaunch, and ✕ closes it."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, open_chat, screen, ui  # noqa: E402
from _qa_common import BOT, is_ipad, open_sheet, swipe_sheet_down  # noqa: E402


def open_sheet_quick(q):
    """The otter's tap (the toast is read right after, so no waiting here); the otter is on just for the tap."""
    q.setup("otter", do="enable", on="1")
    time.sleep(1.5)
    q.tap(id="relay-otter")
    q.setup("otter", do="enable", on="0")

META = {"id": "agent-control/sheet-minimize", "title": "The agent's sheet: open, minimize, everywhere, relaunch",
        "spec": "docs/relay-agent-control.md", "flows": ["AC-ANY-F1", "AC-ANY-F3", "OTTER-F14"], "tags": ["agent-control", "sheet", "regression", "ipad"],
        "bugs": ["AGEN-017"],
        "surfaces": ["relay-agent-sheet"],
        }


def run(q):
    # The bar's flow (OTTER-F14): with the floating otter on, the sheet would collapse into the otter instead.
    q.setup("otter", do="enable", on="0")
    chat_list(q)
    open_sheet_quick(q)
    # The context toast («Контекст · Чаты») lives ~4 s, about as long as a tree read plus OCR on Mojo: read the
    # screen right away (QA 2026-12-15: the scenario failed on timing alone, the toast is there at once).
    seen, deadline = False, time.time() + 6
    while time.time() < deadline and not seen:
        seen = any(q.L("Context", "Контекст") in t.label for t in q.d.texts())
        if seen:
            q.shot("sheet-open")
    expect(q, seen, "no context toast («Контекст · Чаты») when the sheet opens over the chat list")
    q.see(id="relay-agent-sheet", timeout=5)
    time.sleep(4.0)  # the context toast goes before the swipe
    if is_ipad(q):
        ipad(q)
        return
    swipe_sheet_down(q)        # the phone's card
    time.sleep(1.5)
    q.not_see(id="relay-agent-sheet", timeout=2)
    q.shot("sheet-minimized")
    open_chat(q, "Town Square")
    q.shot("bar-in-chat")
    q.launch()
    time.sleep(5)
    q.shot("bar-after-relaunch")
    expect(q, screen(q).get("kind") is not None, "no screen after relaunch")
    # ✕ closes it (AC-ANY-F3), and no minimized agent is left behind for the next scenario: Telegram's bar sits under
    # every later screen (rc-2: its unlabelled close button failed browser/address-typing-controls-labelled).
    q.step("The bar brings the agent back; ✕ closes it; no bar left")
    q.tap_text("Agent Browser", below=q.screen_h - 130)
    time.sleep(1.5)
    sheet = q.see(id="relay-agent-sheet", timeout=5)
    # Telegram's modal ✕ (top-left of the card) has no label in the tree: its place in the card.
    q.tap_xy(sheet.x + 37, sheet.y + 39, "the agent sheet's ✕ (Telegram's modal close, unlabelled in the tree)")
    time.sleep(1.5)
    q.not_see(id="relay-agent-sheet", timeout=2)
    q.not_see("Agent Browser", below=q.screen_h - 130, ocr="only", timeout=2)  # the bar's title, not the tab-bar button
    q.shot("closed")


def ipad(q):
    """AGEN-017: the iPad's form sheet follows a drag down from its header and, let go, goes into the agent button left
    of the tab bar (Telegram has no minimized bar in the split layout); the button brings it back; ✕ closes it. (rc-2:
    the card slid off the bottom: it went into a bar the split layout does not have and was gone.)"""
    sheet = q.see(id="relay-agent-sheet", timeout=5)
    frames = q.record("minimize", lambda: (swipe_sheet_down(q, sheet), time.sleep(1.2)))
    start = None
    lowest = 0
    for _, path in frames[::2]:
        found = [e for e in q.frame_texts(path) if BOT.lower() in e.label.lower() and abs(e.cx - (sheet.x + sheet.w / 2)) < 40]
        if not found:
            continue
        y = min(e.cy for e in found)
        start = y if start is None else start
        lowest = max(lowest, y - start)
    q.log("the card's title went down by %d pt during the drag" % lowest)
    # Where the card goes once let go: into the agent button, through the corner left of the card (the master
    # column's bottom, where nothing else moves), or off the bottom of the screen, which that corner never sees.
    # (The button left of the tab bar is at the master column's bottom-left; under the modal it is not in the tree.)
    # The dim lifting changes the whole column alike: the same-sized region above it is the control.
    corner = (0, q.screen_h - 240, sheet.x - 8, 240)
    control = (0, q.screen_h - 480, sheet.x - 8, 240)
    motion = q.frame_motion(frames, corner)
    calm = dict(q.frame_motion(frames, control))
    peak = max(m - calm.get(t, 0.0) for t, m in motion)
    q.log("the card through the agent button's corner: peak change %.1f over the column above it" % peak)
    q.shot("sheet-minimized")
    expect(q, lowest > 150, "the form sheet did not follow the drag (its title moved %d pt)" % lowest)
    expect(q, peak > 6.0, "the sheet did not go into the agent button (nothing passed its corner, peak %.1f): it was "
           "dismissed, not minimized" % peak)
    q.not_see(id="relay-agent-sheet", timeout=2)
    open_chat(q, "Town Square")
    q.shot("chat-under")
    q.step("The agent button brings the sheet back; ✕ closes it")
    sheet = open_sheet(q)
    q.shot("sheet-again")
    q.tap_xy(sheet.x + 37, sheet.y + 39, "the agent sheet's ✕ (Telegram's modal close, unlabelled in the tree)")
    time.sleep(1.5)
    q.not_see(id="relay-agent-sheet", timeout=2)
    q.shot("closed")
