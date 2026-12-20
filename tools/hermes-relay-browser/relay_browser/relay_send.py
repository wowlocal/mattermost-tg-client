"""Messages to other people go through the person's confirmation, in code (docs/relay-inline-widgets.md §8; the
owner's rule and genui-principles ACT-2: sending something to other people is confirmed, small things are not).

- ``relay_message_send(to, text)`` posts a confirm card (who, the exact text) and sends nothing. The card's state
  keeps the recipient and a hash of the text.
- ``relay_message_send(to, text, confirm_post_id)`` sends only when that card was confirmed by the person's tap
  (``done == "confirm"``, set by the widget worker, not by the model) or by a plain yes in their own latest message
  after the card (read here from Mattermost, never taken from the model), for exactly that recipient and text. It sends a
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
# A yes in words to the confirm card, read by code from the person's own latest message after the card (the model's
# word is never enough): the whole message is a plain yes ("да", "да, отправляй", "ok send it"), nothing else.
_YES = (r"(да|ага|угу|ок|окей|давай|го|отправляй|отправь|отсылай|шли|подтверждаю|верно|всё|все|так|пожалуйста|"
        r"конечно|можно|yes|yep|yeah|ok|okay|sure|send|it|go|ahead|confirm|please|right|👍)")
YES_RE = re.compile(rf"^\W*{_YES}(\W+{_YES})*\W*$", re.I)
THUMBS_RE = re.compile(r"^\s*👍[\U0001F3FB-\U0001F3FF]?\s*$")
_TRANSLIT = str.maketrans({"a": "а", "b": "б", "v": "в", "g": "г", "d": "д", "e": "е", "z": "з", "i": "и", "k": "к",
                           "l": "л", "m": "м", "n": "н", "o": "о", "p": "п", "r": "р", "s": "с", "t": "т", "u": "у",
                           "f": "ф", "h": "х", "c": "к", "y": "й", "j": "дж", "w": "в", "x": "кс", "q": "к"})


def is_yes(words: str, names=()) -> bool:
    """A plain yes, optionally with the recipient's name («да, отправь Бобу»); nothing else (GENU-113)."""
    words = " ".join(str(words or "").split())
    if len(words) > 60:
        return False
    if THUMBS_RE.match(words) or YES_RE.match(words):
        return True
    stems = {n.lower()[:3] for n in names if n and len(n) >= 3}
    stems |= {n.lower().translate(_TRANSLIT)[:3] for n in names if n and len(n) >= 3 and n.isascii()}
    rest = [w for w in re.findall(r"[\w👍]+", words.lower()) if not any(w.startswith(st) for st in stems)]
    return bool(rest) and len(rest) < len(re.findall(r"[\w👍]+", words.lower())) and bool(
        YES_RE.match(" ".join(rest)))


def _said_yes(base, token, post_id: str, person_id: str, names=()) -> bool:
    """The person's own latest message after the confirm card is a short yes (they answered the card in words)."""
    from . import _request
    status, card = _request("GET", f"{base}/api/v4/posts/{post_id}", token, None, timeout_s=10)
    if status != 200 or not isinstance(card, dict) or not card.get("channel_id"):
        return False
    posts = [p for p in recent_posts(base, token, card["channel_id"], int(card["create_at"]) + 1)
             if isinstance(p, dict) and p.get("user_id") == person_id and not p.get("type")]
    if not posts:
        return False
    last = max(posts, key=lambda p: p["create_at"])
    words = " ".join(str(last.get("message") or "").split())
    return is_yes(words, names)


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


REPLACED = {"ru": "Заменено новым сообщением", "en": "Replaced by a new message"}
SEND_CARDS_WINDOW_MS = 7 * 24 * 3600 * 1000


def recent_posts(base, token, channel: str, since_ms: int, pages: int = 2) -> list[dict]:
    """The chat's posts created since ``since_ms``, newest first. Paged newest-first: Mattermost's ``?since=`` gave 0
    posts for the last hour of a busy DM and the oldest 1000 for a week (v7 sends: a replaced card was not found)."""
    from . import _request
    out = []
    for page in range(pages):
        status, got = _request("GET", f"{base}/api/v4/channels/{channel}/posts?page={page}&per_page=200", token, None,
                               timeout_s=10)
        if status != 200 or not isinstance(got, dict):
            break
        found = got.get("posts") or {}
        posts = ([found[i] for i in got["order"] if i in found] if got.get("order") else
                 sorted(found.values(), key=lambda p: -int(p.get("create_at") or 0)))
        seen = {p.get("id") for p in out}
        out += [p for p in posts if int(p.get("create_at") or 0) >= since_ms and p.get("id") not in seen]
        if not posts or int(posts[-1].get("create_at") or 0) < since_ms:
            break
    return out


def _send_cards(base, token, channel: str, bot_id: str) -> list[dict]:
    """The bot's confirm cards for messages to others in this chat (newest last): {id, create_at, state, update_at}."""
    since = int(__import__("time").time() * 1000) - SEND_CARDS_WINDOW_MS
    out = []
    for p in recent_posts(base, token, channel, since):
        w = (p.get("props") or {}).get("relay_widget") if isinstance(p, dict) else None
        if p.get("user_id") != bot_id or not isinstance(w, dict) or '"snd"' not in str(w.get("public_data") or ""):
            continue
        try:
            state = json.loads(w.get("public_data") or "{}")
        except ValueError:
            continue
        if isinstance(state, dict) and state.get("snd"):
            out.append({"id": p["id"], "create_at": int(p.get("create_at") or 0), "state": state,
                        "update_at": p.get("update_at")})
    return sorted(out, key=lambda c: c["create_at"])


def _is_open(state: dict) -> bool:
    return state.get("done") is None and not state.get("closed") and not state.get("res")


def set_caption(post_id: str, message: str) -> bool:
    """The post's message (the caption under a card), edited to match a settled card (GENU-102)."""
    from . import _credentials, _request
    base, token = _credentials()
    if not (base and token and post_id and str(message or "").strip()):
        return False
    status, _ = _request("PUT", f"{base}/api/v4/posts/{post_id}/patch", token, {"message": str(message)[:300]},
                         timeout_s=10)
    return status == 200


def _supersede(base, token, channel: str, bot_id: str, lang: str) -> list[str]:
    """Closes every open confirm card for a message to others in this chat (a new one replaces them, GENU-101)."""
    from . import widgets
    closed = []
    for card in _send_cards(base, token, channel, bot_id):
        if not _is_open(card["state"]):
            continue
        state = dict(card["state"], closed=REPLACED[lang])
        answer = json.loads(widgets.relay_widget_update({"post_id": card["id"], "if_update_at": card["update_at"],
                                                         "public_data": json.dumps(state, ensure_ascii=False,
                                                                                   separators=(",", ":"))}))
        if answer.get("ok"):
            set_caption(card["id"], REPLACED[lang])
            closed.append(card["id"])
    return closed


def _json_state(current) -> dict:
    try:
        state = json.loads((current or {}).get("public_data") or "{}")
    except ValueError:
        return {}
    return state if isinstance(state, dict) else {}


def _send(args: dict) -> str:
    from . import _credentials, _request, _target
    from . import widget_templates as T, widgets
    to, text = str(args.get("to") or "").strip(), str(args.get("text") or "").strip()
    base, token = _credentials()
    person_id, channel, problem = _target()
    if problem or not (base and token):
        return json.dumps({"ok": False, "error": "no_chat", "detail": problem or "no Mattermost credentials"})
    if str(args.get("confirm_post_id") or "").strip() and not (to and text):
        # After the tap only the card's id is needed: the card keeps whom and (when it fits) what it confirmed.
        current, problem = widgets._read_state(base, token, str(args["confirm_post_id"]).strip())
        snd = (_json_state(current) if not problem else {}).get("snd") or {}
        to, text = to or str(snd.get("to") or ""), text or str(snd.get("t") or "")
    if not to or not text:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "to (a username) and text are required"})
    user = _user(base, token, to)
    if user is None:
        return json.dumps({"ok": False, "error": "unknown_person", "detail": f"no user {to!r} on this server",
                           "sent": False})
    shown = user.get("first_name") or user.get("nickname") or user["username"]
    post_id = str(args.get("confirm_post_id") or "").strip()
    if not post_id:  # the confirmation first: nothing is sent now
        lang = "ru" if re.search(r"[а-яё]", text, re.I) else "en"
        data = {"title": (f"Отправить сообщение @{user['username']}?" if lang == "ru" else
                          f"Send @{user['username']} a message?"),
                "rows": [{"label": "Кому" if lang == "ru" else "To", "value": f"{shown} (@{user['username']})"},
                         {"label": "Текст" if lang == "ru" else "Text", "value": text[:60]}],
                "effect": (f"Придёт от бота в личные сообщения, с подписью «от тебя»." if lang == "ru" else
                           "It arrives as a DM from the bot, signed as from you."),
                "confirm_label": "Отправить" if lang == "ru" else "Send", "lang": lang,
                "done_label": "Подтверждено" if lang == "ru" else "Confirmed"}
        from . import widget_genui as G
        G._SENDING.on = True
        try:
            built = T.build("confirm", data)
        finally:
            G._SENDING.on = False
        if not built["ok"]:
            return json.dumps(built, ensure_ascii=False)
        status, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=10)
        replaced = _supersede(base, token, channel, (me or {}).get("id") or "", lang) if status == 200 else []
        state = json.loads(built["public_data"])
        state["snd"] = {"to": user["id"], "h": _text_hash(text)}
        full = dict(state, snd=dict(state["snd"], t=text))  # the text too when it fits: the tap's turn needs only the id
        if len(json.dumps(full, ensure_ascii=False, separators=(",", ":")).encode()) <= 1000:
            state = full
        post = {"html": built["html"], "caption": built["caption"], "allow_queries": True, "queries": built["queries"],
                "public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":")), "snapshot": False,
                "_report": False}
        result = json.loads(widgets.relay_widget_post(post))
        if not result.get("ok"):
            return json.dumps(dict(result, sent=False), ensure_ascii=False)
        return json.dumps({"ok": True, "sent": False, "confirm_post_id": result["post_id"],
                           **({"replaced": replaced} if replaced else {}),
                           "next": "Nothing is sent yet. End your turn in a few words; when the tap comes as "
                                   "[relay_widget] … act:confirm, or they answer yes in words, call "
                                   f"relay_message_send(confirm_post_id='{result['post_id']}') (the card keeps whom "
                                   "and what; the tool checks their answer). On act:cancel or a no send nothing."}, ensure_ascii=False)
    # Sending: only on the person's confirm tap for exactly this recipient and text.
    current, problem = widgets._read_state(base, token, post_id)
    if problem:
        return json.dumps(dict(problem, sent=False), ensure_ascii=False)
    try:
        state = json.loads(current.get("public_data") or "{}")
    except ValueError:
        state = {}
    snd = state.get("snd") or {}
    if state.get("closed"):
        return json.dumps({"ok": False, "error": "replaced", "sent": False,
                           "detail": "That card was replaced by a newer one (or closed): nothing is sent from it. "
                                     "Use the newest card's id, or post a new confirmation."}, ensure_ascii=False)
    status, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=10)
    cards = _send_cards(base, token, channel, (me or {}).get("id") or "")
    newer = [c for c in cards if c["id"] != post_id and c["create_at"] > next(
        (c2["create_at"] for c2 in cards if c2["id"] == post_id), 0)]
    if newer:
        return json.dumps({"ok": False, "error": "not_newest", "sent": False,
                           "detail": "A newer confirm card exists in this chat: only the newest one can send. Nothing "
                                     "was sent."}, ensure_ascii=False)
    if state.get("done") is None and not state.get("closed") and _said_yes(base, token, post_id, person_id,
                                                                            (user.get("username"), user.get("first_name"),
                                                                             user.get("nickname"))):
        state["done"] = "confirm"  # a yes in words to this card, read from the person's own message
    if state.get("done") != "confirm":
        return json.dumps({"ok": False, "error": "not_confirmed", "sent": False,
                           "detail": "The person has not confirmed that card (a tap on Send, or a plain yes in "
                                     "their last message) or they cancelled. Send nothing; wait for their answer."})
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
    set_caption(post_id, res.lstrip("✓✕ ").strip())
    return json.dumps({"ok": sent, "sent": sent, "to": user["username"], "card": res,
                       **({"next": "The confirm card now shows the outcome: that is the receipt, post no other card. "
                                   "Say it in a few words."} if sent else {}),
                       **({} if sent else {"error": "send_failed", "detail": "the server did not take the message"})},
                      ensure_ascii=False)


SCHEMA_DESC = ("Send a message to another person (a Mattermost user) for the person you talk to. The only way to "
               "message others: first call it with to and text, which shows them a confirm card and sends nothing; "
               "after their act:confirm tap or a yes in words call it with confirm_post_id alone (it checks). Never send with scripts or the bot's "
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
                                     []))
    ctx.register_hook("pre_tool_call", pre_tool_call)
