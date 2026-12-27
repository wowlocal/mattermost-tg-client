"""Exploration probe (not a gate scenario): when the agent's sheet comes back over Settings ▸ Уведомления, does the
«Контекст: …» info toast show, and for how long? Two ways back: Telegram's minimized bar (otter off) and the otter
(the sheet collapsed into it). OCR is read every ~0.6 s for 8 s after each restore and logged."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "agent-control"))
from _qa_common import (close_bar_if_any, close_sheet, minimize_sheet, open_sheet, restore_from_bar,  # noqa: E402
                        settings_page, swipe_sheet_down, to_root)

META = {"id": "tmp/qa-context-toast-probe", "title": "probe: context toast after restore", "flows": [], "tags": ["tmp"]}


def watch(q, label):
    t0 = time.time()
    seen = []
    while time.time() - t0 < 8.0:
        texts = [t.label for t in q.d.texts() if "онтекст" in t.label or "ontext" in t.label]
        seen.append("%.1fs:%s" % (time.time() - t0, texts))
        if texts and len([s for s in seen if "[]" not in s]) == 1:
            q.shot("%s-toast" % label)
    q.log("%s OCR timeline: %s" % (label, " | ".join(seen)))
    return any("[]" not in s for s in seen)


def run(q):
    to_root(q, "chats")
    close_bar_if_any(q)
    # 1) Telegram's bar (otter off), as agent-control/sheet-context
    open_sheet(q)
    minimize_sheet(q)
    settings_page(q, "Notifications and Sounds", "Уведомления и звуки")
    q.see(q.L("Notifications", "Уведомления"), timeout=4)
    H = q.screen_h
    q.tap_text("Agent Browser", below=H - 75)
    bar = watch(q, "bar")
    q.shot("bar-after")
    close_sheet(q)
    time.sleep(1.0)
    # 2) fresh open over the same page (otter on)
    q.setup("otter", do="enable", on="1")
    time.sleep(3.0)
    q.tap(id="relay-otter")
    fresh = watch(q, "otter-fresh")
    q.shot("otter-fresh-after")
    # 3) collapse into the otter and tap it again
    swipe_sheet_down(q)
    time.sleep(2.0)
    q.tap(id="relay-otter")
    again = watch(q, "otter-restore")
    q.shot("otter-restore-after")
    close_sheet(q)
    q.log("RESULT bar=%s otter-fresh=%s otter-restore=%s" % (bar, fresh, again))
