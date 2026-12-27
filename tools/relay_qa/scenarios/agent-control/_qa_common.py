"""Black-box QA steps for agent control (relay/qa-agent-control), on top of _ac_common. Files starting with _ are not
scenarios.

Everything the person does is real input (taps, typing, swipes). The bot's side is `q.seed("ui", ...)` (the dev bot's
`ui_*` command through the plugin) and server reads are `q.seed(...)` too; both are SEED-logged.
"""
import time

from _ac_common import BOT, expect, hold, is_ipad, screen, setting, toast_sees, ui  # noqa: F401


def H(q):
    if not hasattr(q, "screen_h"):
        q.screen()
    return q.screen_h


def tab(q, en, ru):
    """A tab of Telegram's floating tab bar, by its visible title (the bar is not in the accessibility tree)."""
    H(q)
    if q.find(q.L(en, ru), ocr="only", below=q.screen_h - 160):
        q.tap_text(q.L(en, ru), below=q.screen_h - 160)
    else:
        # iPad: Telegram's bar shows icons only (no titles, no labels in the tree): its items are the 53×40 groups in
        # the bar, left to right Chats, Activity, Settings.
        items, seen = [], set()
        for e in q.screen():
            if e.y > q.screen_h - 120 and 44 <= e.w <= 62 and 34 <= e.h <= 46 and e.type == "Group" \
                    and round(e.x) not in seen:
                seen.add(round(e.x))
                items.append(e)
        items.sort(key=lambda e: e.x)
        if not items:
            # iOS 27 iPad (rc-3 lanes): the icons are not in the tree at all. They sit evenly between the round agent
            # button and the Apps button (Chats, Activity, Settings; measured on the 13" iPad: 108, 170, 230 pt).
            agent = q.find(id="relay-browser-entry-tabbar")
            apps = q.find(id="relay-tabbar-accessory")
            if not agent and apps:
                # rc-4: no agent button while the otter is on; the bar sits where the button's room was (the group is
                # centred), so the measured spacing holds from a point one button-and-gap left of the bar.
                bar = [e for e in q.screen() if e.y > q.screen_h - 120 and e.w > 150 and e.h >= 40 and e.x + e.w < apps[0].x]
                if bar:
                    b0 = min(bar, key=lambda e: e.x)
                    agent = [type("P", (), {"cx": b0.x - apps[0].w / 2.0 - 8.0, "cy": apps[0].cy})()]
            if agent and apps:
                a, b = agent[0], apps[0]
                xs = {"Chats": a.cx + 0.25 * (b.cx - a.cx), "Activity": a.cx + 0.4875 * (b.cx - a.cx),
                      "Settings": a.cx + 0.7125 * (b.cx - a.cx)}
                if en in xs:
                    q.tap_xy(xs[en], a.cy, "the «%s» tab (iPad: an icon, not in the tree; between the agent and Apps buttons)"
                             % q.L(en, ru))
                    time.sleep(1.2)
                    return
        order = {"Chats": 0, "Activity": 1, "Settings": len(items) - 1}
        if not items or en not in order:
            q.fail("tab «%s»: no titled tab and no icon items in the bar" % en)
        it = items[order[en]]
        q.tap_xy(it.cx, it.cy, "the «%s» tab (iPad: an icon without a title or label)" % q.L(en, ru))
    time.sleep(1.2)


def to_root(q, which="chats"):
    """Back to a tab's root by real input: the sheet minimized or closed first, then Back until a root, then the tab."""
    for _ in range(6):
        kind = screen(q)
        k = kind.get("kind")
        if k == "agent_sheet":
            minimize_sheet(q)             # the iPad's form sheet too (AGEN-017)
            continue
        if k == "chats" or (k == "settings" and kind.get("page") == "settings"):
            break
        q.back()
        time.sleep(0.9)
    if which == "chats":
        if screen(q).get("kind") != "chats":
            tab(q, "Chats", "Чаты")
    else:
        if screen(q).get("page") != "settings":
            tab(q, "Settings", "Настройки")
    want = "chats" if which == "chats" else "settings"
    expect(q, screen(q).get("kind") == want, "could not get to the %s tab's root" % which)


def bar_title(q):
    """Telegram's minimized bar «<bot>» at the bottom (OCR: the bar is not in the accessibility tree)."""
    return q.find(BOT, ocr="only", below=H(q) - 75)


def close_bar_if_any(q):
    """Telegram's minimized bar's ✕ (left, unlabelled in the tree): nothing minimized for the next step."""
    if bar_title(q):
        q.tap_xy(28, q.screen_h - 50, "the minimized bar's ✕ (Telegram's bar, unlabelled in the tree)")
        time.sleep(1.2)


def open_sheet(q):
    """The agent's sheet from its entry: the floating otter (rc-4: the only agent entry; the round slot left of the tab
    bar is the person's browser). Scenarios that turned the otter off for Telegram's bar (minimize_sheet) get it on just
    for the tap (SETUP) and off again once the sheet is up."""
    was_off = not q.find(id="relay-otter")
    if was_off:
        q.setup("otter", do="enable", on="1")
        time.sleep(3.0)   # its arrival (fade and bounce) is over before the tap
    q.tap(id="relay-otter")
    time.sleep(1.8)
    if not q.wait_for(id="relay-agent-sheet", timeout=4):
        q.step("The sheet did not come up: tap the otter once more")
        q.tap(id="relay-otter")
        time.sleep(1.8)
    sheet = q.see(id="relay-agent-sheet", timeout=6)
    if was_off:
        q.setup("otter", do="enable", on="0")
    return sheet


def minimize_sheet(q):
    """A swipe down from the card's top minimizes it into Telegram's bar. With the floating otter on (the default since
    relay/otter) the sheet collapses into the otter instead (docs/relay-otter.md, OTTER-F14): agent control's flows
    are about the bar, so the otter is turned off first (SETUP; the otter's own scenarios turn it back on)."""
    q.setup("otter", do="enable", on="0")
    swipe_sheet_down(q)
    time.sleep(1.6)


def swipe_sheet_down(q, sheet=None):
    """A swipe down from the sheet's header, wherever the card is (the phone's card under the status bar, the iPad's
    centred form sheet: AGEN-017)."""
    sheet = sheet or q.see(id="relay-agent-sheet", timeout=5)
    H(q)
    q.swipe("down", at=(sheet.x + sheet.w / 2, sheet.y + 40), distance=0.65 if q.screen_w < 700 else 0.5)


def close_sheet(q):
    sheet = q.see(id="relay-agent-sheet", timeout=5)
    # Telegram's modal ✕ (top-left of the card) has no label in the tree: its place in the card.
    q.tap_xy(sheet.x + 37, sheet.y + 39, "the agent sheet's ✕ (Telegram's modal close, unlabelled in the tree)")
    time.sleep(1.5)


def restore_minimized(q):
    """The minimized sheet back: Telegram's bar on a phone; on the iPad's split layout (no bar there) the agent button,
    which the sheet went into (AGEN-017)."""
    if is_ipad(q):
        return open_sheet(q)
    return restore_from_bar(q)


def restore_from_bar(q):
    H(q)
    q.tap_text(BOT, below=q.screen_h - 75)
    time.sleep(1.8)
    return q.see(id="relay-agent-sheet", timeout=6)


def composer(q):
    """The chat composer (Telegram's TextArea has no label; the lowest one on screen). A person who never talked to
    the bot sees Telegram's «Старт» in its place (a fresh lane's user): they tap it first, as anyone would."""
    areas = q.find(type="TextArea", below=H(q) * 0.45)
    if not areas:
        start = [e for e in q.find(("Start", "Старт"), exact=True, ocr=True) if e.cy > H(q) * 0.6]
        if start:
            q.log("(the bot's chat was never started: «Старт» first)")
            q.tap_xy(start[-1].cx, start[-1].cy, "«Старт» (a bot chat the person never started)")
            time.sleep(2.0)
            areas = q.find(type="TextArea", below=H(q) * 0.45)
    if not areas:
        q.fail("no composer on screen")
    # The sheet over a Settings page: the page's text fields (Профиль: Псевдоним, Должность) stay in the tree under
    # the card, a few points lower than the sheet's composer. The front-most of the lowest band is the composer: the
    # tree lists what is in front later (rc-3 otter2: the tap went to the page's field and opened the attach menu).
    lowest = max(e.cy for e in areas)
    band = [e for e in areas if e.cy > lowest - 30]
    return band[-1]


def send_text(q, text):
    """Type into the composer and press Send (Cyrillic through the pasteboard). A composer in a sheet that has just
    come up can miss the first focus tap: the text is checked and put in once more if it is not there."""
    for attempt in range(2):
        c = composer(q)
        q.tap_xy(c.cx, c.cy, "the composer (Telegram's TextArea, no label)")
        time.sleep(1.5)
        if any(ord(ch) > 127 for ch in text):
            q.paste(text)
        else:
            q.type(text)
        time.sleep(0.8)
        if any(text[:12] in (e.value or "") for e in q.find(type="TextArea", below=H(q) * 0.45)):
            break
        q.log("(the composer did not take the text, attempt %d)" % (attempt + 1))
    deadline = time.time() + 6
    while True:
        sends = [e for e in q.find(("Send", "Отправить"), exact=True, type="Button") if e.w > 20 and e.h > 20]
        if sends or time.time() > deadline:
            break
        time.sleep(0.4)
    if not sends:
        q.fail("no Send button after typing")
    q.tap_xy(sends[0].cx, sends[0].cy, "Send (%s)" % sends[0].label)
    q.tapped_ids.discard(None)
    time.sleep(1.5)


def mine_since(q, since_ms, n=15):
    """The person's posts in the bot DM (topics included) since a moment, newest first (server, SEED)."""
    posts = q.seed("dm_posts", n=n, since_ms=since_ms).get("posts", [])
    return [p for p in posts if p.get("mine") and (p.get("create_at") or 0) >= since_ms]


def now_ms():
    return int(time.time() * 1000)


def settings_page(q, row_en, row_ru):
    """A Settings row on the Settings tab's root, by real taps (scrolled into the middle when it is low)."""
    to_root(q, "settings")
    H(q)
    label = q.L(row_en, row_ru)
    for _ in range(3):
        found = [e for e in q.find(label, exact=True) if 120 < e.cy < q.screen_h - 160]
        if found:
            q.tap(label, exact=True, below=120, above=q.screen_h - 160)
            time.sleep(1.5)
            return
        # iPad: Settings is the left column; a swipe at the screen's centre lands on the empty detail column and
        # scrolls nothing (the 11-inch iPad has Оформление below the fold, the 13-inch one did not).
        q.swipe("up", at=(0.18, 0.6) if q.screen_w >= 700 else None, distance=0.3)
        time.sleep(0.8)
    q.fail("no Settings row %r" % label)


def scroll_to_text(q, text, tries=16):
    """Swipe the chat up until `text` is on screen above the composer (a chat opens at its first unread: on the shared
    UX lanes 170+ unread posts). iPad: only the chat's own column (the chat list's row quotes the last message too)."""
    H(q)
    left = q.screen_w * 0.4 if q.screen_w >= 700 else -1

    def visible():
        # The bubble itself: its value starts with the text (a chat-list row quotes it after «Исходящее сообщение», and
        # on iPad a hidden folder page of the list lies under the chat's column).
        return [e for e in q.find(text) if 100 < e.cy < q.screen_h - 85 and e.cx > left
                and ((e.value or "").lstrip().startswith(text) or text in (e.label or ""))]
    for _ in range(tries):
        found = visible()
        if found:
            return found[0]
        q.swipe("up", at=(0.5 if left < 0 else 0.7, 0.55), distance=0.35)
        time.sleep(0.8)
    found = visible()
    if found:
        return found[0]
    q.fail("could not scroll to %r" % text)
