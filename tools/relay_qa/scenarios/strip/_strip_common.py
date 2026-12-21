"""Shared steps for the agent status strip (docs/relay-agent-status-strip.md). Files starting with _ are not scenarios.

The agent's state is seeded with the debug remote's made-up task (`agent-browser do=island-demo`, SETUP only); it
drives the same model the strip reads. What a person does (opening a chat, tapping the strip) is real input.

The navigation-bar check compares frames: the agent's indicator (the strip `relay-agent-status-bar`, or on builds
before it the floating island `relay-island`) against every control and title of the top bars, from the
accessibility tree and, for what the tree does not list (Telegram's glass bar buttons), from the recognized text.
"""
import time

BOT = "Agent Browser"
INDICATORS = ("relay-agent-status-bar", "relay-island")
# Glyph-free names of the demo tasks (island-demo's defaults): what the strip names.
WORKING_TITLE = "DNS · корзина"
NEEDS_TITLE = "Запись МИД · Минск"


def seed(q, state, **kw):
    """The made-up task in `state` (working | needs | done | off)."""
    kw = {k: str(v) for k, v in kw.items()}
    out = q.setup("agent-browser", do="island-demo", state=state, **kw)
    time.sleep(1.2)  # the bar's slide (0.3 s) and the layout pass after it
    return out


def indicator(q, timeout=6.0):
    """The agent's indicator on screen: the strip, or the island on builds before it. Fails when there is none."""
    deadline = time.time() + timeout
    while True:
        for e in q.screen():
            if e.id in INDICATORS and e.w > 0 and e.h > 0:
                q.log("INDICATOR %r #%s" % (e, e.id))
                return e
        if time.time() > deadline:
            q.fail("the agent's state is shown nowhere (no %s)" % " / ".join(INDICATORS))
        time.sleep(0.5)


def _visible(e):
    """A control's drawn part: Telegram's glass bar controls report a touch frame padded beyond the 44 pt capsule
    they draw (the browser's address field: 76 pt around a 44 pt field); keep the centred 44 pt."""
    if e.h <= 50:
        return (e.x, e.y, e.w, e.h)
    return (e.x, e.y + (e.h - 44.0) / 2.0, e.w, 44.0)


def _overlap(a, b):
    ax, ay, aw, ah = _visible(a)
    bx, by, bw, bh = (b.x, b.y, b.w, b.h)
    w = min(ax + aw, bx + bw) - max(ax, bx)
    h = min(ay + ah, by + bh) - max(ay, by)
    return max(0.0, w) * max(0.0, h)


def _nav_band(q, ind):
    """How far down the top bars reach: below the indicator by a navigation bar (and a search field) at least."""
    return max(ind.y + ind.h, 60) + 110


def nav_not_covered(q, texts=(), ids=(), what=""):
    """Nothing of the top bars lies under the agent's indicator: no titled control or title of the tree in the band
    under the status bar, none of `ids`, and each of `texts` is on screen whole (read off the pixels) and clear of it."""
    ind = indicator(q)
    band = _nav_band(q, ind)
    covered = []
    for e in q.screen():
        if e.id in INDICATORS or (e.id or "").startswith("relay-island") or (e.id or "").startswith("relay-debug-"):
            continue
        if e.type in ("Application", "Window", "Slider", "ScrollView", "Group", "Other") and not e.id:
            continue
        if e.w <= 0 or e.h <= 0 or e.h > 80 or e.w > q.screen_w * 0.9:
            continue
        if (e.id or "").startswith(("relay-approval-", "relay-progress-", "relay-hub-card-")):
            continue  # a message's or card's own buttons scrolled under the bars (UX rc-1 final, rc-ux-large): content
        if (e.label or "").startswith(("Ваше сообщение", "Your message", "Сообщение от", "Message from",
                                       "Входящее сообщение", "Incoming message", "Исходящее сообщение",
                                       "Outgoing message")):
            continue  # a message bubble scrolled under the bars (rc-2, rc-ux-large: «Ваше сообщение, что тут
            # решили?»): content, not a bar's control
        if e.type == "GenericElement" and len(e.value or "") > 20:
            continue  # a bot's message bubble (label: the sender, value: the text) scrolled under the bars (iPad, rc-3
            # full run: «Agent Browser» [«📦 Посылка DHL — виджет…»] at y 18): content
        if e.y < 0:
            continue  # scrolled off the top (a message's button above the screen, UX rc-1 final): not a bar's control
        # (iPad: a message's width is measured against the detail column, right of the 320 pt list.)
        if e.w > (q.screen_w - 320 if q.screen_w >= 700 else q.screen_w) * 0.6:
            continue  # a message cell or its full-width button («2 ответа») scrolled under the bars: content, not a
            # top bar's control (QA and rc-1 final runs; the bars' controls and titles are narrower)
        if not (e.label or e.id) or e.y > band:
            continue
        if e.x >= ind.x - 1 and e.y >= ind.y - 1 and e.x + e.w <= ind.x + ind.w + 1 and e.y + e.h <= ind.y + ind.h + 1:
            continue  # the indicator's own text
        if _overlap(e, ind) > 4.0:
            covered.append(e)
    q.check(not covered, "%snothing of the top bars under the agent's indicator %r: %s" % (
        (what + ": ") if what else "", ind, ", ".join("%r #%s" % (e, e.id) for e in covered[:6]) or "none"))
    for ident in ids:
        found = [e for e in q.find(id=ident) if e.w > 0 and e.h > 0]
        q.check(bool(found), "%s is on screen" % ident)
        q.check(_overlap(found[0], ind) <= 4.0, "%s %r is clear of the indicator %r" % (ident, found[0], ind))
    for text in texts:
        # Exact first; the Hub hint's dot after «Чаты» (a card was posted for the hint) is read into the title by OCR
        # («Чаты •», final run), so then the title as a part of the line.
        exact = q.find(text, ocr="only", exact=True, above=band)
        seen = exact[0] if exact else q.see(text, ocr="only", timeout=4, above=band)
        # OCR boxes are a couple of points loose: a 1–2 pt brush at the strip's edge is not a covered title.
        vertical = min(seen.y + seen.h, ind.y + ind.h) - max(seen.y, ind.y)
        q.check(_overlap(seen, ind) <= 4.0 or vertical <= 2.0, "«%s» %r is clear of the indicator %r" % (
            text if isinstance(text, str) else text[0], seen, ind))
    return ind


def chat_list(q):
    q.see(("Chats", "Чаты"), ocr="only", timeout=15)   # by its pixels: with Hub cards the hint button (label «Hub») lies over the title in the tree


def open_bot_dm(q, name=BOT):
    """The bot's DM from the chat list (a real tap on its row)."""
    q.step("Open the DM with %s" % name)
    q.tap(name)
    q.see(("Voice message", "Голосовое сообщение"), timeout=10)


def strip(q, timeout=6.0):
    """The strip itself (the status bar's or the row under a call's bar); fails on the island."""
    deadline = time.time() + timeout
    while True:
        found = [e for e in q.find(id="relay-agent-status-bar") if e.w > 0 and e.h > 0]
        if found:
            q.log("STRIP %r [%s]" % (found[0], getattr(found[0], "value", "")))
            q.assertions += 1
            return found[0]
        if time.time() > deadline:
            island = [e for e in q.find(id="relay-island") if e.w > 0]
            q.fail("no status bar strip (relay-agent-status-bar)%s" % (": the floating island shows instead %r" % island[0] if island else ""))
        time.sleep(0.5)


def tap_strip(q, bar):
    """Tap the strip's line of text, as a person taps Telegram's call bar: on a phone the upper part of the bar is the
    system status bar, whose touches never reach the app."""
    q.tap_xy(bar.cx, bar.y + bar.h - 12, "the strip's line of text")
