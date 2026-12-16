"""Shared steps for agent control (docs/relay-agent-control.md). Files starting with _ are not scenarios.

The bot's side is the dev bot sending the same `ui_*` command Hermes sends (`q.seed("ui", ...)`, through the plugin,
SEED-logged); what the person does (taps, typing, Undo, Back) is real input. Toasts and banners are held up until
tapped (`agent-control do=hold on=1`, SETUP) so a 5 s timer never decides a run.
"""
import json
import time

BOT = "Agent Browser"


def hold(q, on=True):
    q.setup("agent-control", do="hold", on="1" if on else "0")


def ui(q, action, **args):
    """The bot's command and the device's answer (the result object), or the view on failure."""
    view = q.seed("ui", action=action, args=args, timeout=25)
    result = view.get("result") if isinstance(view.get("result"), dict) else None
    q.log("UI %s %s -> %s" % (action, json.dumps(args, ensure_ascii=False)[:100], json.dumps(result or view, ensure_ascii=False)[:300]))
    return result if result is not None else view


def setting(q, id, chat=None):
    """A setting's current value as the device reads it (not the action under test: a read changes nothing)."""
    args = {"ids": [id]}
    if chat:
        args["chat"] = chat
    out = ui(q, "ui_settings_get", **args)
    for s in out.get("settings", []):
        if s.get("id") == id:
            return s.get("value")
    return None


def is_ipad(q):
    """The regular-width layout (split view, a form sheet for the agent)."""
    app = next((e for e in q.screen() if e.type == "Application"), None)
    return bool(app and app.w >= 700)


def toast_sees(q, text, timeout=6.0):
    """A toast's text read by OCR, also when it wraps (iPad: the toast sits in the narrow chat-list column and
    «Ночной режим → Вкл» takes two lines)."""
    wants = text if isinstance(text, (list, tuple)) else [text]
    norm = lambda s: " ".join(s.replace("\u00a0", " ").split())  # noqa: E731
    deadline = time.time() + timeout
    while True:
        texts = q.d.texts()
        joined = norm(" ".join(t.label for t in texts))
        hit = [w for w in wants if norm(w) in joined]
        if hit:
            q.assertions += 1
            q.log("TOAST-SEE %r" % hit[0])
            first = norm(hit[0]).split(" ")[0]
            return next((t for t in texts if first in t.label), texts[0])
        if time.time() > deadline:
            q.fail("expected to see %r" % (wants,))
        time.sleep(0.5)


def screen(q):
    return ui(q, "ui_screen").get("screen") or {}


def expect(q, cond, message):
    if not cond:
        q.fail(message)
    q.assertions += 1


def chat_list(q):
    """The chat list, by real taps (Back until the Chats tab's list is on top)."""
    for _ in range(4):
        kind = screen(q).get("kind")
        if kind == "chats":
            return
        if kind == "agent_sheet":
            if is_ipad(q):
                # iPad: the form sheet cannot minimize (AGEN-017): its ✕ (Telegram's modal close, unlabelled).
                sheet = q.see(id="relay-agent-sheet", timeout=5)
                q.tap_xy(sheet.x + 37, sheet.y + 39, "the agent sheet's ✕ (iPad: it cannot minimize, AGEN-017)")
                time.sleep(1.5)
                continue
            # The agent's sheet: a swipe down from its top minimizes it into the bar.
            q.swipe("down", at=(210, 110), distance=0.65)
            time.sleep(1.5)
            continue
        q.back()
        time.sleep(0.8)
    expect(q, screen(q).get("kind") == "chats", "could not get back to the chat list")


def open_chat(q, title):
    """A real tap on the chat's row; once more if the list was still moving (a just-seeded post reorders it, and the
    first tap then lands on no row: rc-2 deeplink runs)."""
    for attempt in range(2):
        # The row on the chat list (below the header: at AX-XL a retry by title alone hit the open chat's own title
        # and opened its profile, rc-2 UX review).
        rows = [e for e in q.find(title) if e.y > 100 and e.type != "Group"]
        if rows:
            q.tap_xy(rows[0].cx, rows[0].cy, "the chat row «%s»" % title)
        else:
            q.tap(title)
        deadline = time.time() + 8.0
        now = {}
        while time.time() < deadline:
            now = screen(q)
            if now.get("kind") == "chat":
                break
            time.sleep(0.8)
        if now.get("kind") == "chat":
            break
        q.log("the chat did not open (attempt %d): %s" % (attempt + 1, now))
        if now.get("kind") != "chats":
            break                                     # somewhere else: no second tap on a stranger's title
    time.sleep(0.8)
