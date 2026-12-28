"""Shared steps for the bot's permission question (docs/relay-consent-alert.md). Files starting with _ are not scenarios.

The bot's side is the dev bot's browser command through the plugin (`q.seed("agent_command", …)`, SEED: the bot's turn
in the story); the person's side is real input on Telegram's alert, found and tapped by its text (Telegram's
`AlertScreen` has no accessibility identifiers). `reset` forgets the bot's permission and stops its tasks (SETUP), so
every scenario starts with a bot the person has not allowed.
"""
import time

FIXTURES = "127.0.0.1:8895"
URL = "http://%s/long.html" % FIXTURES
# The title's first words: Telegram's 300 pt alert wraps «Разрешить доступ к / браузеру?», and OCR reads line by line.
TITLE = ("Allow Browser", "Разрешить доступ")
ALLOW = ("Allow", "Разрешить")
ALWAYS = ("Always Allow", "Разрешить всегда")
CANCEL = ("Cancel", "Отмена")
# The old custom card's and sheet's identifiers (rc-1): never on screen with the alert.
CARD_IDS = ("relay-agent-card-consent", "relay-agent-card-allow", "relay-agent-card-deny", "relay-agent-card-allow-always",
            "relay-agent-consent-sheet", "relay-agent-consent-allow", "relay-agent-consent-deny")


BOT = "Agent Browser"


def open_bot_dm(q):
    """The person is in the bot's chat when it asks (a real tap on its row in the chat list)."""
    q.step("Open the DM with %s" % BOT)
    q.see(("Chats", "Чаты"), ocr="only", timeout=20)   # by its pixels: with Hub cards the hint button (label «Hub») lies over the title in the tree
    q.tap(BOT)
    q.see(("Voice message", "Голосовое сообщение"), timeout=10)


def reset(q):
    """The bot is not allowed (forgotten) and has no task: the next command asks."""
    q.setup("agent-browser", do="forget")
    time.sleep(1.0)


def ask(q, url=URL, timeout_ms=90000, **kw):
    """The bot sends a command that needs the browser; returns the command's id at once."""
    q.step("The bot asks to open %s" % (url or kw.get("action", "")))
    out = q.seed("agent_command", url=url, timeout_ms=timeout_ms, **kw)
    return out["id"]


def watch_task(q, task):
    """The button identifier ends in /<task>. An exact lookup of the prefix waited the entire timeout."""
    buttons = q.wait_for(id="relay-start-task-open-*", timeout=20)
    target = [e for e in buttons if e.id.endswith("/" + task)]
    q.check(len(target) == 1, "the start page offers «Смотреть» for task %s" % task)
    q.tap(id=target[0].id)


def outcome(q, cid, wait=30.0):
    """The bot's view of its command: "ok", an error code ("denied", "timeout", …) or "pending"."""
    view = q.seed("agent_result", id=cid, wait=wait)
    if view.get("pending"):
        return "pending"
    if view.get("state") == "done":
        result = view.get("result") or {}
        return "ok" if result.get("ok") else (result.get("error") or "failed")
    return view.get("error") or view.get("state") or "?"


def expect_outcome(q, cid, want, wait=30.0):
    got = outcome(q, cid, wait=wait)
    wants = want if isinstance(want, (list, tuple)) else (want,)
    q.check(got in wants, "the bot's command answers %s: %r" % (" or ".join(wants), got))
    return got


def see_alert(q, timeout=40.0):
    """Telegram's alert is up: its title, and its three buttons stacked under the text. Returns the title's box."""
    title = q.see(TITLE, ocr="only", timeout=timeout)
    time.sleep(0.8)  # Telegram's spring
    for words in (ALLOW, ALWAYS, CANCEL):
        q.see(words, ocr="only", exact=True, timeout=4)
    return title


def alert_lines(q, title):
    """The alert's own recognized lines: from its title down to «Отмена», within its 300 pt width (the chat behind the
    dim is not the alert)."""
    q.screen()
    cancel = q.find(CANCEL, ocr="only", exact=True)
    bottom = (cancel[0].y + cancel[0].h) if cancel else q.screen_h
    lines = [t for t in q.d.texts() if title.y - 4 <= t.cy <= bottom + 4 and abs(t.cx - q.screen_w / 2.0) < 155]
    q.log("ALERT TEXT %s" % " / ".join(t.label for t in lines))
    return lines


def no_card(q):
    """Not the rc-1 card or sheet (BROW-050)."""
    found = [e for e in q.screen() if e.id in CARD_IDS and e.w > 0]
    q.check(not found, "no custom permission card or sheet on screen: %s" % ", ".join("#%s" % e.id for e in found[:4]))


def tap_button(q, words):
    """One of the alert's buttons, by its whole text (so «Разрешить» is not «Разрешить всегда» nor the title)."""
    q.tap_text(words, exact=True)


def alert_gone(q, timeout=4.0):
    q.not_see(TITLE, ocr="only", timeout=timeout)
