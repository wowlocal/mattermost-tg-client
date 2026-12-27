"""Agent control on Android (docs/relay-agent-control.md, "(e)"): the bot's side is the dev bot's `ui_*` command through
the plugin (`q.seed("ui", ...)`, SEED-logged, as Hermes sends it); what the person does is real input. Android has no
debug remote in the runner, so toasts are read within their 5 s and the screen is asked with `ui_screen` (a read that
changes nothing). Files starting with _ are not scenarios."""
import json
import time

BOT = "Agent Browser"


def ui(q, action, **args):
    view = q.seed("ui", action=action, args=args, timeout=25)
    result = view.get("result") if isinstance(view.get("result"), dict) else None
    q.log("UI %s %s -> %s" % (action, json.dumps(args, ensure_ascii=False)[:100], json.dumps(result or view, ensure_ascii=False)[:300]))
    return result if result is not None else view


def screen(q):
    return ui(q, "ui_screen").get("screen") or {}


def setting(q, id, chat=None):
    args = {"ids": [id]}
    if chat:
        args["chat"] = chat
    for s in ui(q, "ui_settings_get", **args).get("settings", []):
        if s.get("id") == id:
            return s.get("value")
    return None


def expect(q, cond, message):
    if not cond:
        q.fail(message)
    q.assertions += 1


def chat_list(q):
    """Back until the chat list is on top (the agent's sheet and its minimized tab closed)."""
    for _ in range(5):
        kind = screen(q).get("kind")
        if kind == "chats":
            break
        if kind == "agent_sheet":
            q.tap(("Go back", "Назад"), exact=True)
        else:
            q.key("back")
        time.sleep(1.0)
    expect(q, screen(q).get("kind") == "chats", "could not get back to the chat list")
    closed = q.find(("Close, " + BOT, "Закрыть, " + BOT))
    if closed:
        q.tap(("Close, " + BOT, "Закрыть, " + BOT))
        time.sleep(1.0)


def open_sheet_from_otter(q):
    """rc-4: the otter is the only agent entry (the round slot left of the tab bar is the person's browser). With the
    otter off (a scenario about Telegram's bar), it is turned on just for the tap (SETUP) and off again."""
    off = not q.find(id="relay-otter")
    if off:
        ui(q, "ui_settings_set", id="relay.otter", value=True)
        time.sleep(1.5)
    q.tap(id="relay-otter")
    if off:
        time.sleep(1.0)
        ui(q, "ui_settings_set", id="relay.otter", value=False)
