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
        q.tap(title)
        if q.wait_for(("Voice Message", "Голосовое сообщение"), type="Button", timeout=5):
            break
        q.log("the chat did not open (attempt %d)" % (attempt + 1))
    time.sleep(0.8)
