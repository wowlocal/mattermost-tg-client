"""Messages to other people go through the person's confirmation, in code (docs/relay-inline-widgets.md §8; the
owner's rule and genui-principles ACT-2: sending something to other people is confirmed, small things are not).

- ``relay_message_send(to, text)`` posts a confirm card (who, the exact text) and sends nothing. The card's state
  keeps the recipient and a hash of the text.
- ``relay_message_send(to, text, confirm_post_id)`` sends only when that card was confirmed by the person's tap
  (``done == "confirm"``, set by the widget worker, not by the model) for exactly that recipient and text. It sends a
  DM from the bot, signed with the person's name, and writes the outcome on the card (sent / not sent), so the card
  never says "sending" forever.
- ``pre_tool_call`` refuses terminal, code and script calls that reach the Mattermost API with the bot's token (the
  r1-r4 evals saw the bot post as itself with ``curl`` and wait 346 s on a command approval nobody sees in Relay).
"""

from __future__ import annotations

import hashlib
import json
import logging
import re

logger = logging.getLogger(__name__)

TOOLSET = "relay_widgets"
TOKEN_RE = re.compile(r"(MATTERMOST_TOKEN|RELAY_BROWSER_MM_TOKEN|/api/v4/(posts|channels/direct|users/[^\s\"']*/"
                      r"(posts|channels))|mmctl\s+post|/hooks/[a-z0-9]{20,})", re.I)
GUARD_MESSAGE = ("Refused: messages to people are not sent with scripts or the bot's token. To send a message to "
                 "another person use relay_message_send(to, text): it shows the person a confirm card first and "
                 "sends on their tap.")


def _text_hash(text: str) -> str:
    return hashlib.sha256(" ".join(str(text or "").split()).encode()).hexdigest()[:12]


def _user(base, token, name: str):
    from . import _request
    name = str(name or "").strip().lstrip("@")
    if re.fullmatch(r"[a-z0-9]{26}", name):
        status, u = _request("GET", f"{base}/api/v4/users/{name}", token, None, timeout_s=10)
    else:
        status, u = _request("GET", f"{base}/api/v4/users/username/{name.lower()}", token, None, timeout_s=10)
    return u if status == 200 and isinstance(u, dict) and u.get("id") else None


def relay_message_send(args: dict, **_kw) -> str:
    try:
        return _send(dict(args or {}))
    except Exception as e:
        logger.warning("relay_message_send failed: %s", e, exc_info=True)
        return json.dumps({"ok": False, "error": "send_failed", "detail": f"{type(e).__name__}: {str(e)[:200]}",
                           "sent": False})


def _send(args: dict) -> str:
    from . import _credentials, _request, _target
    from . import widget_templates as T, widgets
    to, text = str(args.get("to") or "").strip(), str(args.get("text") or "").strip()
    if not to or not text:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "to (a username) and text are required"})
    base, token = _credentials()
    person_id, channel, problem = _target()
    if problem or not (base and token):
        return json.dumps({"ok": False, "error": "no_chat", "detail": problem or "no Mattermost credentials"})
    user = _user(base, token, to)
    if user is None:
        return json.dumps({"ok": False, "error": "unknown_person", "detail": f"no user {to!r} on this server",
                           "sent": False})
    shown = user.get("first_name") or user.get("nickname") or user["username"]
    post_id = str(args.get("confirm_post_id") or "").strip()
    if not post_id:  # the confirmation first: nothing is sent now
        lang = "ru" if re.search(r"[а-яё]", text, re.I) else "en"
        data = {"title": (f"Отправить сообщение {shown}?" if lang == "ru" else f"Send {shown} a message?"),
                "rows": [{"label": "Кому" if lang == "ru" else "To", "value": f"{shown} (@{user['username']})"},
                         {"label": "Текст" if lang == "ru" else "Text", "value": text[:60]}],
                "effect": (f"Придёт от бота в личные сообщения, с подписью «от вас»." if lang == "ru" else
                           "It arrives as a DM from the bot, signed as from you."),
                "confirm_label": "Отправить" if lang == "ru" else "Send", "lang": lang,
                "done_label": "Подтверждено, отправляю" if lang == "ru" else "Confirmed, sending"}
        built = T.build("confirm", data)
        if not built["ok"]:
            return json.dumps(built, ensure_ascii=False)
        state = json.loads(built["public_data"])
        state["snd"] = {"to": user["id"], "h": _text_hash(text)}
        post = {"html": built["html"], "caption": built["caption"], "allow_queries": True, "queries": built["queries"],
                "public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":")), "snapshot": False,
                "_report": False}
        result = json.loads(widgets.relay_widget_post(post))
        if not result.get("ok"):
            return json.dumps(dict(result, sent=False), ensure_ascii=False)
        return json.dumps({"ok": True, "sent": False, "confirm_post_id": result["post_id"],
                           "next": "Nothing is sent yet. End your turn in a few words; when the tap comes as "
                                   "[relay_widget] … act:confirm, call relay_message_send(to, text, "
                                   f"confirm_post_id='{result['post_id']}') with the same to and text. On act:cancel "
                                   "send nothing."}, ensure_ascii=False)
    # Sending: only on the person's confirm tap for exactly this recipient and text.
    current, problem = widgets._read_state(base, token, post_id)
    if problem:
        return json.dumps(dict(problem, sent=False), ensure_ascii=False)
    try:
        state = json.loads(current.get("public_data") or "{}")
    except ValueError:
        state = {}
    snd = state.get("snd") or {}
    if state.get("done") != "confirm":
        return json.dumps({"ok": False, "error": "not_confirmed", "sent": False,
                           "detail": "The person has not tapped Send on that card (or tapped Cancel). Send nothing; "
                                     "wait for their tap."})
    if snd.get("to") != user["id"] or snd.get("h") != _text_hash(text):
        return json.dumps({"ok": False, "error": "not_what_was_confirmed", "sent": False,
                           "detail": "The recipient or the text differ from the confirmed card: post a new "
                                     "confirmation with relay_message_send(to, text)."})
    if state.get("res"):
        return json.dumps({"ok": False, "error": "already_sent", "sent": False, "detail": state["res"]},
                          ensure_ascii=False)
    status, bot = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=10)
    status, person = _request("GET", f"{base}/api/v4/users/{person_id}", token, None, timeout_s=10)
    who = (person or {}).get("username") or "person"
    status, dm = _request("POST", f"{base}/api/v4/channels/direct", token, [bot["id"], user["id"]], timeout_s=10)
    sent = False
    if status in (200, 201) and isinstance(dm, dict) and dm.get("id"):
        status, post = _request("POST", f"{base}/api/v4/posts", token,
                                {"channel_id": dm["id"], "message": f"{text}\n\n— от @{who}"}, timeout_s=15)
        sent = status in (200, 201)
    lang = "ru" if re.search(r"[а-яё]", text, re.I) else "en"
    res = (f"✓ Отправлено @{user['username']}" if lang == "ru" else f"✓ Sent to @{user['username']}") if sent \
        else ("✕ Не отправлено" if lang == "ru" else "✕ Not sent")
    state["res"] = res
    widgets.relay_widget_update({"post_id": post_id, "if_update_at": current.get("update_at"),
                                 "public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":"))})
    return json.dumps({"ok": sent, "sent": sent, "to": user["username"], "card": res,
                       **({} if sent else {"error": "send_failed", "detail": "the server did not take the message"})},
                      ensure_ascii=False)


SCHEMA_DESC = ("Send a message to another person (a Mattermost user) for the person you talk to. The only way to "
               "message others: first call it with to and text, which shows them a confirm card and sends nothing; "
               "after their act:confirm tap call it again with confirm_post_id. Never send with scripts or the bot's "
               "token.")


def pre_tool_call(tool_name: str = "", args=None, **_kw):
    """Refuses scripts that reach the Mattermost API with the bot's token (messaging people goes through the card)."""
    try:
        if tool_name not in ("terminal", "execute_code", "write_file", "patch") or not isinstance(args, dict):
            return None
        text = " ".join(str(args.get(k) or "") for k in ("command", "code", "content", "new_string", "patch"))
        if TOKEN_RE.search(text):
            logger.info("relay_browser: refused a %s call that messages through the Mattermost API", tool_name)
            return {"action": "block", "message": GUARD_MESSAGE}
    except Exception as e:  # a broken guard must not take the terminal down with it
        logger.warning("relay_browser send guard failed open: %s", e)
    return None


def register(ctx) -> None:
    from . import _schema
    ctx.register_tool(name="relay_message_send", toolset=TOOLSET, emoji="✉️", handler=relay_message_send,
                      schema=_schema("relay_message_send", SCHEMA_DESC,
                                     {"to": {"type": "string", "description": "The recipient's username (bob or @bob)"},
                                      "text": {"type": "string", "description": "The message, exactly as it will go"},
                                      "confirm_post_id": {"type": "string",
                                                          "description": "The confirm card's post id, after the "
                                                                         "person's act:confirm tap"}},
                                     ["to", "text"]))
    ctx.register_hook("pre_tool_call", pre_tool_call)
