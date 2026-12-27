"""Regression SETT-001: a switch row's long title stays clear of the switch, the Telegram way (cut with «…»). Telegram's
ItemListSwitchItem reserved 64 pt for a 51 pt switch; the iOS 26 glass switch is 63 pt, so «Все ответы в
отслеживаемых тредах» (Settings › Уведомления › Push-уведомления и упоминания › ТРЕДЫ) ran under it uncut. The other
switch rows on the screen keep their whole titles."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "browser"))
from _pixels import pixels  # noqa: E402

META = {
    "id": "settings/switch-title-clear",
    "title": "Switch rows: a long title is cut before the switch, not under it",
    "flows": [],
    "tags": ["settings", "regression", "l10n", "ipad"],
    "bugs": ["SETT-001"],
    # The title fits beside the switch in English; the Russian one is the long one.
    "run_on": {"lang": ["ru"]},
}


def switch_left(q, row):
    """The switch's left edge in a row, in points: along the row's middle, the first pixel from the text's end on
    that is not the row's white (the switch's track, on or off)."""
    p = pixels(q, upto_pt=row.cy + 4)
    y = int(row.cy * p.scale)
    start = int((row.x + row.w + 6) * p.scale)
    r = p.rows[y]
    for x in range(start, p.w - int(30 * p.scale)):
        i = x * p.bpp
        if min(r[i], r[i + 1], r[i + 2]) < 225:
            return x / p.scale
    return None


def settings_tab(q):
    """The tab bar's Settings tab. The iPad's bar shows icons only: agent-control's `tab()` finds it by position."""
    q.screen()
    if q.find(q.L("Settings", "Настройки"), exact=True, ocr="only", below=q.screen_h - 160):
        q.tap_text(q.L("Settings", "Настройки"), exact=True, below=q.screen_h - 160)
        return
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "agent-control"))
    from _qa_common import tab  # noqa: E402
    tab(q, "Settings", "Настройки")


def run(q):
    q.step("Settings › Уведомления и звуки › Push-уведомления и упоминания")
    q.screen()
    if q.screen_w >= 700:
        # iPad: an icon-only tab bar (agent-control's helper finds Settings) and Settings in the list column.
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "agent-control"))
        from _qa_common import tab  # noqa: E402
        tab(q, "Settings", "Настройки")
        time.sleep(1.2)
        q.swipe("up", at=(0.18, 0.6), distance=0.3)
    else:
        q.tap_text(q.L("Settings", "Настройки"), exact=True, below=q.screen_h - 160)
        time.sleep(1.2)
        q.swipe("up", distance=0.3)
    q.tap(q.L("Notifications and Sounds", "Уведомления и звуки"), exact=True, below=120)
    time.sleep(1.2)
    for _ in range(4):
        if q.find(q.L("Push Notifications and Mentions", "Push-уведомления и упоминания")):
            break
        q.swipe("up", distance=0.3)
    q.tap(q.L("Push Notifications and Mentions", "Push-уведомления и упоминания"))
    time.sleep(1.5)
    # ТРЕДЫ is there only while push is «Упоминания, личные…» (with «Вся активность» every reply is pushed anyway): a
    # fresh account (rc-3 full lane) has «Вся активность». Pick the mentions option first (put back at the end).
    restore = None
    if not q.wait_for(q.L("THREADS", "ТРЕДЫ"), ocr="only", timeout=2):
        q.tap_text(q.L("Mentions, direct", "Упоминания, личные"))
        time.sleep(1.5)
        restore = q.L("All activity", "Вся активность")
    # A person whose name fills «О моём имени (…)» has the section lower: scroll it into view (rc-3 full run).
    for _ in range(3):
        if q.wait_for(q.L("THREADS", "ТРЕДЫ"), ocr="only", timeout=2) and q.find("@channel", ocr="only"):
            break
        q.swipe("up", distance=0.25)
        time.sleep(0.8)
    q.see(q.L("THREADS", "ТРЕДЫ"), ocr="only", timeout=8)
    q.shot("push-and-mentions")

    # A short switch row, for where the switches start (every switch on the screen is at the same place), and the
    # threads row. (OCR reads «Об» as «06» now and then: the row by «@channel» alone.) At the largest text sizes the
    # short row is below the fold under the threads row: the list scrolls until both are on screen.
    def rows():
        texts = q.d.texts()
        low = q.screen_h - 110   # Telegram's minimized bar may sit at the bottom
        short = [t for t in texts if "@channel" in t.label and 120 < t.cy < low]
        threads = [t for t in texts if ("Все ответы" in t.label or "All replies" in t.label) and 120 < t.cy < low]
        return short, threads
    short, threads = rows()
    for _ in range(3):
        if short and threads:
            break
        q.swipe("up", distance=0.2, settle=1.0)
        short, threads = rows()
    q.check(bool(short), "the «@channel, @all и @here» switch row is on screen")
    left = switch_left(q, short[0])
    q.check(left is not None and left > q.screen_w * 0.6, "the switches start at x=%s" % left)

    q.check(bool(threads), "the threads switch row's title is on screen")
    title = threads[0]
    # The title's last dark pixel (OCR boxes run ~6 pt past the glyphs) against the switch's own frame in the tree
    # (the pixel scan above starts at the glass switch's soft halo): rc-3 full run measured 301 pt vs 308 pt.
    end = title.x + title.w
    boxes = [e for e in q.find(type="CheckBox") if abs(e.cy - title.cy) < 26]
    frame = boxes[0].x if boxes else left
    pix = pixels(q, upto_pt=title.y + title.h + 2)
    dark = 0
    for ypt in range(int(title.y), int(title.y + title.h) + 1):
        r = pix.rows[int(ypt * pix.scale)]
        for x in range(int(title.x * pix.scale), int(frame * pix.scale)):
            i = x * pix.bpp
            if max(r[i], r[i + 1], r[i + 2]) < 110:
                dark = max(dark, x)
    if dark:
        end = dark / pix.scale
    q.log("threads title «%s» ends at x=%.1f (pixels), the switch's frame starts at x=%.1f (halo %.1f)"
          % (title.label, end, frame, left))
    q.check(end <= frame - 4.0, "the threads title ends (x=%.1f) before the switch (x=%.1f)" % (end, frame))
    q.check(title.label.rstrip().endswith(("…", "...", "тредах", "follow")),
            "the title is whole or cut with «…» («%s»), not cut off by the switch" % title.label)
    # The short rows keep their whole titles.
    q.see("@channel, @all", ocr="only", timeout=2)
    if restore:
        q.swipe("down", distance=0.4)
        q.tap_text(restore)
        time.sleep(1.0)
    q.back()
