"""Regression AGEN-016: the agent's sheet going into Telegram's minimized bar and back is Telegram's mini-app morph:
one title (and one ✕) at every frame on the way down, and on the way up the card rises with its header (rc-2: the
title doubled for ~0.15 s going down; coming up the card rose headerless and the header faded in ~0.3 s after it had
landed). Both ways are recorded (simctl) and every frame is read (OCR): the agent's title centred on the screen."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (BOT, H, bar_title, close_bar_if_any, close_sheet, expect, hold, open_sheet,  # noqa: E402
                        swipe_sheet_down, to_root)

META = {
    "id": "agent-control/sheet-morph",
    "title": "Sheet ↔ bar: one title at every frame; the card rises with its header",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-ANY-F1"],
    "tags": ["agent-control", "sheet", "regression"],
    "bugs": ["AGEN-016"],
    "surfaces": ["relay-agent-sheet"],
    "run_on": {"size": ["default", "small", "large"]},   # Telegram's minimized bar is the phone's: in the iPad's split layout the sheet goes into the agent button (AGEN-017)
}


ROWS = []


LOOKALIKES = str.maketrans("CcOoAaEePpXxMHKTBy", "СсОоАаЕеРрХхМНКТВу")


def is_placeholder(label, placeholder):
    for text in (label.strip(), label.strip().translate(LOOKALIKES)):
        cut = text.rstrip("…. ")
        if text == placeholder or (len(cut) >= 3 and text != cut and placeholder.startswith(cut)):
            return True
    return False


def titles(q, texts):
    """The agent's name drawn centred (the sheet's header, the bar's header): not the chat list's row, which starts
    after the avatar (on iPad in the left column). At AX-XL the row's name is long enough to sit near the centre: the
    places where the chat list itself shows the name (read before the sheet opens) are the row, not a title."""
    def is_row(t):
        return any(abs(t.cy - r.cy) < 5 and abs(t.cx - r.cx) < 15 for r in ROWS)
    return [t for t in texts if BOT.lower() in t.label.lower() and abs(t.cx - q.screen_w / 2) < 30 and not is_row(t)]


def run(q):
    # The bar's flow (with the floating otter on, the sheet collapses into the otter instead).
    q.setup("otter", do="enable", on="0")
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    del ROWS[:]
    ROWS.extend(t for t in q.d.texts() if BOT.lower() in t.label.lower())
    q.log("the chat list shows the agent's name at %s" % ", ".join("%.0f,%.0f" % (t.cx, t.cy) for t in ROWS))
    sheet = open_sheet(q)
    time.sleep(4.5)   # the context toast goes first

    q.flow_begin("AC-ANY-F1", "swipe the sheet down into the bar (recorded)")

    def down():
        swipe_sheet_down(q, sheet)
        time.sleep(1.2)
    frames = q.record("minimize", down)
    read = [(t, titles(q, q.frame_texts(path))) for t, path in frames]
    # One line of the title is as tall as the bar's at the end; two copies a few points apart are read as one taller
    # line (or as two lines).
    line = min((e.h for e in read[-1][1]), default=17.0)
    doubled = []
    for t, found in read:
        ys = sorted(round(e.cy) for e in found)
        if (len(ys) >= 2 and ys[-1] - ys[0] > 3) or any(e.h > line * 1.3 for e in found):
            doubled.append("%.2fs: %s" % (t, ", ".join("%r@%d h%d" % (e.label, e.cy, e.h) for e in found)))
    q.log("MINIMIZE frames with two titles: %d of %d (one line: %d pt)" % (len(doubled), len(frames), line))
    q.shot("minimized")
    expect(q, bool(bar_title(q)), "the sheet did not go into the minimized bar")
    problems = []
    if doubled:
        problems.append("the title shows twice while the sheet goes into the bar: %s" % "; ".join(doubled[:4]))

    q.flow_begin("AC-ANY-F1", "tap the bar: the sheet comes back up (recorded)")

    def up():
        q.tap_text(BOT, below=H(q) - 75, settle=0.0)
        time.sleep(1.6)
    frames = q.record("restore", up)
    # The card is on screen from the first frame its composer shows (its placeholder; the chat list has none), rising
    # or landed: from there on every frame must have the agent's title above the composer.
    placeholder = q.L("Message", "Сообщение")
    headless, card_frames = [], 0
    for t, path in frames:
        texts = q.frame_texts(path)
        # The placeholder may be cut short beside a wide Apps pill («Сооб…», at AX-XL «Соо…», which OCR may read
        # in Latin look-alikes).
        field = [e for e in texts if is_placeholder(e.label, placeholder)]
        if not field and not card_frames:
            continue
        card_frames += 1
        bottom = field[0].cy if field else q.screen_h
        if not [e for e in titles(q, texts) if e.cy < bottom - 40]:
            headless.append("%.2fs" % t)
    q.log("RESTORE frames with the card: %d; without a header: %d" % (card_frames, len(headless)))
    q.shot("restored")
    expect(q, card_frames >= 3, "the card was not followed through the restore (%d frames)" % card_frames)
    if headless:
        problems.append("the card is up without its header (title/✕) in %d frames: %s"
                        % (len(headless), ", ".join(headless[:6])))
    expect(q, not problems, " | ".join(problems))
    close_sheet(q)
    q.not_see(id="relay-agent-sheet", timeout=3)
