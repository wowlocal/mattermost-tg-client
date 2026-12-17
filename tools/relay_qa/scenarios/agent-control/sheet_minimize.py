"""AC-ANY-F1, AC-ANY-F3: the agent's sheet opens from the tab-bar button over the chat list, minimizes into Telegram's
bar on swipe down, the bar is on other screens, comes back on tap and after a relaunch, and ✕ closes it."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ac_common import chat_list, expect, open_chat, screen, ui  # noqa: E402

META = {"id": "agent-control/sheet-minimize", "title": "The agent's sheet: open, minimize, everywhere, relaunch",
        "spec": "docs/relay-agent-control.md", "flows": ["AC-ANY-F1", "AC-ANY-F3", "OTTER-F14"], "tags": ["agent-control", "sheet"],
        "surfaces": ["relay-agent-entry-tabbar", "relay-agent-sheet"],
        "run_on": {"size": ["default", "small", "large"]},   # phones only while AGEN-017 is open: the iPad's sheet cannot minimize
        }


def run(q):
    # The bar's flow (OTTER-F14): with the floating otter on, the sheet would collapse into the otter instead.
    q.setup("otter", do="enable", on="0")
    chat_list(q)
    q.tap(id="relay-agent-entry-tabbar")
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
    q.swipe("down", at=(210, 110), distance=0.65)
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
