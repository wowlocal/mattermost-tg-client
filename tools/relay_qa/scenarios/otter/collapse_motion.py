"""OTTE-006 (UX review of d7aac2b422): swiped down, the agent's sheet stopped where the finger let go for ~0.2 s, then the
dim dropped in one frame and the card shrank into the otter from rest; the iPad's drag-down into the agent button
(AGEN-017, the otter off) did the same. Telegram's minimize goes on from the release in the next frame. The collapse is
recorded (simctl, 30 fps) and every pair of consecutive frames compared: between the first and the last frame that
moves (the swipe and the flight), the screen never stands still for 0.15 s, and the dim (on the phone the scaled-back screen
above the card, on the iPad the dim beside the form sheet) changes over several frames, not in one."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, close_sheet, expect, otter, reset, to_root  # noqa: E402
from _qa_common import open_sheet, swipe_sheet_down  # noqa: E402

META = {"id": "otter/collapse-motion", "title": "The sheet goes on from the release into the otter (no stop at the release point)",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F5"], "tags": ["otter", "agent-control", "regression", "ipad"],
        "bugs": ["OTTE-006"], "surfaces": [OTTER, "relay-agent-sheet"]}

STILL = 0.6        # mean pixel change (0–255, quarter-size grey) below which two frames are the same picture
FREEZE = 0.15      # seconds (the UX lane on d7aac2b422: 0.2; a loaded simulator's recording repeats frames for ~0.1 s)
WINDOW = 1.2       # seconds from the first move: the swipe and the flight, nothing after them
DROP = 0.35        # the largest one-frame share of the dim's whole change (d7aac2b422 on rc2: 0.54–0.60; fixed: ~0.1)


def changes(frames):
    from PIL import Image, ImageChops, ImageStat
    out, prev = [], None
    for t, path in frames:
        im = Image.open(path).convert("L")
        im = im.resize((max(1, im.width // 4), max(1, im.height // 4)))
        if prev is not None:
            out.append((t, ImageStat.Stat(ImageChops.difference(im, prev)).mean[0]))
        prev = im
    return out


def dim_drop(q, frames, moving_from, moving_to):
    """The largest one-frame change of the dim's brightness as a share of its whole change during the collapse."""
    from PIL import Image, ImageStat
    first = Image.open(frames[0][1])
    w, h = first.size
    box = (0, int(h * 0.3), int(w * 0.04), int(h * 0.7)) if q.screen_w > 700 else (0, 0, w, int(h * 0.045))
    lum = [ImageStat.Stat(Image.open(path).convert("L").crop(box)).mean[0] for _, path in frames[moving_from:moving_to + 1]]
    total = abs(lum[-1] - lum[0])
    steps = [abs(lum[i] - lum[i - 1]) for i in range(1, len(lum))]
    return (max(steps) / total if total > 8 and steps else 0.0), total


def longest_stop(q, name, frames):
    diffs = changes(frames)
    moving = [i for i, (_, d) in enumerate(diffs) if d >= STILL]
    q.log("%s: %d frames, moving %s" % (name, len(frames), ", ".join("%.2f:%.1f" % (t, d) for t, d in diffs if d >= STILL)))
    if len(moving) < 3:
        return None, 0.0, 0.0
    share, total = dim_drop(q, frames, moving[0], moving[-1] + 1)
    q.log("%s: the dim changes by %.0f, %.0f%% of it in one frame" % (name, total, share * 100))
    best, start = (0.0, None), None
    end = max(i for i in moving if diffs[i][0] <= diffs[moving[0]][0] + WINDOW)
    for i in range(moving[0], end + 1):
        if diffs[i][1] < STILL:
            start = diffs[i - 1][0] if start is None else start
            length = diffs[i][0] - start
            if length > best[0]:
                best = (length, start)
        else:
            start = None
    return best[1], best[0], share


def collapse(q, name):
    sheet = q.see(id="relay-agent-sheet", timeout=6)
    frames = q.record(name, lambda: (swipe_sheet_down(q, sheet), time.sleep(1.4)))
    at, length, share = longest_stop(q, name, frames)
    q.log("%s: the longest stop between moves is %.2f s%s" % (name, length, "" if at is None else " from %.2f s" % at))
    return at, length, share


def run(q):
    problems = []
    reset(q)
    to_root(q, "chats")
    H(q)
    q.flow_begin("OTTER-F5", "the otter's sheet swiped down into the otter (recorded)")
    q.tap(id=OTTER)
    time.sleep(1.8)
    q.see(id="relay-agent-sheet", timeout=6)
    time.sleep(4.5)   # the context toast goes first
    at, length, share = collapse(q, "into-otter")
    q.not_see(id="relay-agent-sheet", timeout=3)
    otter(q)
    q.shot("collapsed")
    if length >= FREEZE:
        problems.append("into the otter: the card stood still for %.2f s at %.2f s" % (length, at))
    if share > DROP:
        problems.append("into the otter: the dim dropped in one frame (%.0f%% of its change)" % (share * 100))
    if q.screen_w > 700:
        q.flow_begin("AC-ANY-F1", "iPad, the otter off: the form sheet dragged down into the agent button (recorded)")
        q.setup("otter", do="enable", on="0")
        time.sleep(0.8)
        open_sheet(q)
        time.sleep(4.5)
        at, length, share = collapse(q, "into-agent-button")
        q.not_see(id="relay-agent-sheet", timeout=3)
        q.shot("collapsed-into-button")
        if length >= FREEZE:
            problems.append("into the agent button: the card stood still for %.2f s at %.2f s" % (length, at))
        if share > DROP:
            problems.append("into the agent button: the dim dropped in one frame (%.0f%% of its change)" % (share * 100))
        open_sheet(q)
        close_sheet(q)
        reset(q)
    else:
        q.tap(id=OTTER)
        time.sleep(1.8)
        close_sheet(q)
    expect(q, not problems, "; ".join(problems))
    to_root(q, "chats")
