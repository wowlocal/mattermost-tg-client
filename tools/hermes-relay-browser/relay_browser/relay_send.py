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
import threading
import time

logger = logging.getLogger(__name__)

TOOLSET = "relay_widgets"
TOKEN_RE = re.compile(r"(MATTERMOST_TOKEN|RELAY_BROWSER_MM_TOKEN|/api/v4/(posts|channels/direct|users/[^\s\"']*/"
                      r"(posts|channels))|mmctl\s+post|/hooks/[a-z0-9]{20,})", re.I)
# A yes in words to the confirm card, read by code from the person's own latest message after the card (the model's
# word is never enough). GENU-205: it starts with a core yes; fillers only after it; never a question.
_CORE = (r"(да|ага|угу|ок|окей|давай|го|отправляй|отправь|отсылай|шли|подтверждаю|конечно|yes|yep|yeah|ok|okay|sure|"
         r"send|go|confirm|👍)")
_FILL = (r"(да|ага|ок|давай|отправляй|отправь|шли|всё|все|так|верно|точно|пожалуйста|конечно|можно|yes|ok|okay|"
         r"sure|send|it|go|ahead|please|right|now|сейчас|обоим|обеим|оба|обе|всем|both|all|them)")
YES_RE = re.compile(rf"^{_CORE}( {_FILL})*$", re.I)
THUMBS_RE = re.compile(r"^\s*👍[\U0001F3FB-\U0001F3FF]?\s*$")
_TRANSLIT = str.maketrans({"a": "а", "b": "б", "v": "в", "g": "г", "d": "д", "e": "е", "z": "з", "i": "и", "k": "к",
                           "l": "л", "m": "м", "n": "н", "o": "о", "p": "п", "r": "р", "s": "с", "t": "т", "u": "у",
                           "f": "ф", "h": "х", "c": "к", "y": "й", "j": "дж", "w": "в", "x": "кс", "q": "к"})


def _is_name(word: str, names) -> bool:
    """A whole name, or the name with a short case ending («Бобу» for Bob), never just a shared stem."""
    for n in names:
        if not n or len(n) < 3:
            continue
        for form in {n.lower(), n.lower().translate(_TRANSLIT) if n.isascii() else n.lower()}:
            if word == form or (word.startswith(form) and len(word) - len(form) <= 2 and not form.isascii()):
                return True
    return False


def is_yes(words: str, names=()) -> bool:
    """A plain yes, optionally with the recipient's name («да, отправь Бобу»); nothing else, never a question."""
    words = " ".join(str(words or "").split())
    if not words or len(words) > 60 or "?" in words:
        return False
    if THUMBS_RE.match(words):
        return True
    tokens = re.findall(r"[\wё]+|👍", words.lower())
    rest = [w for w in tokens if not _is_name(w, names)]
    return bool(rest) and bool(YES_RE.match(" ".join(rest)))


def _said_yes(base, token, card: dict, person_id: str, names=(), topic_root: str | None = None) -> bool:
    """The person's own latest message after the card is a plain yes in the card's topic, with no other card or bot
    question between them (GENU-205: the yes answers this card). Fails closed when the chat cannot be read."""
    posts = recent_posts(base, token, card["channel_id"], int(card["create_at"]) + 1)
    if posts is None:
        return False
    mine = [p for p in posts if p.get("user_id") == person_id and not p.get("type")]
    if not mine:
        return False
    last = max(mine, key=lambda p: p["create_at"])
    if topic_root is not None and (last.get("root_id") or "") != topic_root:
        return False
    between = [p for p in posts if p.get("user_id") == card.get("user_id") and card["create_at"] < p["create_at"]
               < last["create_at"] and p.get("id") != card.get("id")]
    for p in between:
        w = (p.get("props") or {}).get("relay_widget")
        sibling = isinstance(w, dict) and '"snd"' in str(w.get("public_data") or "") and \
            p["create_at"] - card["create_at"] < 60000  # «Бобу и Дейву»: the cards of one request, answered together
        if not sibling and ((isinstance(w, dict) and w.get("allow_queries"))
                            or str(p.get("message") or "").rstrip().endswith("?")):
            return False
    return is_yes(last.get("message"), names)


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
POST_LIMIT = 16000  # Mattermost's post (16383 characters), with room for the card's title above the quote
PREVIEW_CHARS = 160  # a long message's start on the card; the post itself carries all of it


def quoted(text: str) -> str:
    """The message as a Markdown quote, line by line (empty lines kept), as the post body shows it."""
    return "\n".join("> " + line if line.strip() else ">" for line in str(text).split("\n"))


def preview(text: str) -> str:
    """The start of a long message for the card: whole lines up to ~160 characters, cut at a word, with «…»."""
    out = ""
    for line in str(text).split("\n"):
        candidate = (out + "\n" + line) if out else line
        if len(candidate) > PREVIEW_CHARS or candidate.count("\n") >= 4:
            if not out:
                out = line[:PREVIEW_CHARS].rsplit(" ", 1)[0]
            break
        out = candidate
    return out.rstrip() + "…"
SEND_CARDS_WINDOW_MS = 7 * 24 * 3600 * 1000


def recent_posts(base, token, channel: str, since_ms: int, pages: int = 2) -> list[dict] | None:
    """The chat's posts created since ``since_ms``, newest first; None when the chat cannot be read (callers fail
    closed). Paged newest-first: Mattermost's ``?since=`` gave 0 posts for the last hour of a busy DM (v7 sends)."""
    from . import _request
    out: list[dict] = []
    for page in range(pages):
        status, got = _request("GET", f"{base}/api/v4/channels/{channel}/posts?page={page}&per_page=200", token, None,
                               timeout_s=10)
        if status != 200 or not isinstance(got, dict):
            return None if page == 0 else out
        found = got.get("posts") or {}
        posts = ([found[i] for i in got["order"] if i in found] if got.get("order") else
                 sorted(found.values(), key=lambda p: -int(p.get("create_at") or 0)))
        seen = {p.get("id") for p in out}
        out += [p for p in posts if int(p.get("create_at") or 0) >= since_ms and p.get("id") not in seen]
        if not posts or int(posts[-1].get("create_at") or 0) < since_ms:
            break
    return out


def _send_cards(base, token, channel: str, bot_id: str) -> list[dict] | None:
    """The bot's confirm cards for messages to others in this chat (newest last); None when it cannot be read."""
    if not bot_id:
        return None
    posts = recent_posts(base, token, channel, int(time.time() * 1000) - SEND_CARDS_WINDOW_MS)
    if posts is None:
        return None
    out = []
    for p in posts:
        w = (p.get("props") or {}).get("relay_widget") if isinstance(p, dict) else None
        if p.get("user_id") != bot_id or not isinstance(w, dict) or '"snd"' not in str(w.get("public_data") or ""):
            continue
        try:
            state = json.loads(w.get("public_data") or "{}")
        except ValueError:
            continue
        if isinstance(state, dict) and state.get("snd"):
            out.append({"id": p["id"], "create_at": int(p.get("create_at") or 0), "state": state,
                        "update_at": p.get("update_at"), "channel_id": p.get("channel_id"), "user_id": bot_id})
    return sorted(out, key=lambda c: c["create_at"])


def _is_open(state: dict) -> bool:
    return state.get("done") is None and not state.get("closed") and not state.get("res")


def _same_scope(a: dict, b: dict) -> bool:
    """GENU-204: one recipient in one topic. «Бобу и Алисе» are two cards; another topic's card stays open."""
    return a.get("to") == b.get("to") and (a.get("tr") or "") == (b.get("tr") or "")


def set_caption(post_id: str, message: str) -> bool:
    """The post's message (the caption under a card), edited to match a settled card (GENU-102)."""
    from . import _credentials, _request
    base, token = _credentials()
    if not (base and token and post_id and str(message or "").strip()):
        return False
    status, _ = _request("PUT", f"{base}/api/v4/posts/{post_id}/patch", token,
                         {"message": str(message)[:POST_LIMIT]}, timeout_s=10)
    return status == 200


def _supersede(base, token, channel: str, bot_id: str, lang: str, scope: dict) -> list[str]:
    """Closes the open confirm cards for the same recipient in the same topic (a new one replaces them, GENU-101)."""
    from . import widgets
    closed = []
    for card in _send_cards(base, token, channel, bot_id) or []:
        if not _is_open(card["state"]) or not _same_scope(card["state"]["snd"], scope):
            continue
        state = dict(card["state"], closed=REPLACED[lang])
        answer = json.loads(widgets.relay_widget_update({"post_id": card["id"], "if_update_at": card["update_at"],
                                                         "public_data": json.dumps(state, ensure_ascii=False,
                                                                                   separators=(",", ":"))}))
        if answer.get("ok"):
            set_caption(card["id"], REPLACED[lang])
            closed.append(card["id"])
        else:
            logger.warning("relay_browser: a replaced confirm card could not be closed: %s", str(answer)[:200])
    return closed


def _json_state(current) -> dict:
    try:
        state = json.loads((current or {}).get("public_data") or "{}")
    except ValueError:
        return {}
    return state if isinstance(state, dict) else {}


# The texts of the confirm cards, kept in the profile (the card's state is 1024 bytes: GENU-203), and which were sent.
_STORE_LOCK = threading.Lock()


def _store_path():
    from pathlib import Path
    from . import _profile_home, screen_offers
    home = screen_offers._HOME or _profile_home()
    return (Path(home) / "relay_browser" / "send_cards.json") if home else None


def _store_get(post_id: str) -> dict:
    path = _store_path()
    try:
        return (json.loads(path.read_text()) if path and path.exists() else {}).get(post_id) or {}
    except (OSError, ValueError):
        return {}


def _store_update(post_id: str, **values) -> dict:
    """Updates one card's record and returns it as it was before (under a lock: GENU-202's single send)."""
    path = _store_path()
    if path is None:
        return {}
    with _STORE_LOCK:
        try:
            data = json.loads(path.read_text()) if path.exists() else {}
        except (OSError, ValueError):
            data = {}
        before = dict(data.get(post_id) or {})
        data[post_id] = dict(before, **values)
        cutoff = time.time() - 30 * 86400
        data = {k: v for k, v in data.items() if float(v.get("at") or 0) >= cutoff}
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False))
        tmp.replace(path)
        return before


def _topic() -> tuple[str, str]:
    """(a short key of this turn's topic, the topic's thread root as Mattermost writes it in a reply's root_id)."""
    from . import _session, screen_offers
    topic = screen_offers._where()[1] or ""
    return hashlib.sha1(topic.encode()).hexdigest()[:10], _session("HERMES_SESSION_THREAD_ID") or ""


def _refuse(error: str, detail: str, **extra) -> str:
    return json.dumps(dict({"ok": False, "error": error, "sent": False, "detail": detail}, **extra), ensure_ascii=False)


def _send(args: dict) -> str:
    from . import _credentials, _request, _target
    from . import widget_templates as T, widgets
    to, text = str(args.get("to") or "").strip(), str(args.get("text") or "").strip()
    base, token = _credentials()
    person_id, channel, problem = _target()
    if problem or not (base and token):
        return json.dumps({"ok": False, "error": "no_chat", "detail": problem or "no Mattermost credentials"})
    post_id = str(args.get("confirm_post_id") or "").strip()
    if not post_id:
        return _ask(base, token, person_id, channel, to, text)
    # Sending: only from the newest card of this recipient and topic, on its requester's yes, once (GENU-201..206).
    current, problem = widgets._read_state(base, token, post_id)
    if problem:
        return json.dumps(dict(problem, sent=False), ensure_ascii=False)
    state = _json_state(current)
    snd = state.get("snd") or {}
    if not snd:
        return _refuse("not_a_send_card", "That post is not a relay_message_send card: post one with "
                                          "relay_message_send(to, text).")
    status, card_post = _request("GET", f"{base}/api/v4/posts/{post_id}", token, None, timeout_s=10)
    if status != 200 or not isinstance(card_post, dict):
        return _refuse("cannot_verify", "The card could not be read: nothing was sent. Try again in a moment.")
    if card_post.get("channel_id") != channel or (snd.get("by") and snd["by"] != person_id):
        return _refuse("not_this_chat", "That card belongs to another chat or person: nothing was sent.")
    record = _store_get(post_id)
    to = to or str(snd.get("to") or "")
    text = text or str(record.get("text") or "")
    if not to or not text:
        return _refuse("bad_args", "Give to and text as on the card (the card's text was not found here).")
    user = _user(base, token, to)
    if user is None:
        return _refuse("unknown_person", f"no user {to!r} on this server")
    if state.get("closed"):
        return _refuse("replaced", "That card was replaced by a newer one (or closed): nothing is sent from it. Use "
                                   "the newest card's id, or post a new confirmation.")
    status, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=10)
    cards = _send_cards(base, token, channel, (me or {}).get("id") if status == 200 else "")
    mine = next((c for c in cards or [] if c["id"] == post_id), None)
    if cards is None or mine is None:  # GENU-202: fail closed
        return _refuse("cannot_verify", "The chat could not be read to check that this is the newest card: nothing "
                                        "was sent. Try again in a moment, or post a new confirmation.")
    if any(c["create_at"] > mine["create_at"] and _same_scope(c["state"]["snd"], snd) for c in cards):
        return _refuse("not_newest", "A newer confirm card for this person exists here: only the newest one can "
                                     "send. Nothing was sent.")
    if state.get("done") is None and _said_yes(base, token, dict(card_post, user_id=mine["user_id"]), person_id,
                                               (user.get("username"), user.get("first_name"), user.get("nickname")),
                                               snd.get("r")):
        state["done"] = "confirm"  # a yes in words to this card, read from the person's own message
    if state.get("done") != "confirm":
        return _refuse("not_confirmed", "The person has not confirmed that card (a tap on Send, or a plain yes as "
                                        "their next message) or they cancelled. Send nothing; wait for their answer.")
    if snd.get("to") != user["id"] or snd.get("h") != _text_hash(text):
        return _refuse("not_what_was_confirmed", "The recipient or the text differ from the confirmed card: post a "
                                                 "new confirmation with relay_message_send(to, text).")
    if state.get("res") or record.get("claimed"):
        return _refuse("already_sent", str(state.get("res") or "this card already sent its message"))
    # Claim the card before sending (GENU-202): the store (one process) and the card's state (if_update_at) both.
    if _store_update(post_id, claimed=time.time(), at=record.get("at") or time.time()).get("claimed"):
        return _refuse("already_sent", "this card already sent its message")
    lang = "ru" if re.search(r"[а-яё]", text, re.I) else "en"
    state["res"] = "Отправляю…" if lang == "ru" else "Sending…"
    claim = json.loads(widgets.relay_widget_update({"post_id": post_id, "if_update_at": current.get("update_at"),
                                                    "public_data": json.dumps(state, ensure_ascii=False,
                                                                              separators=(",", ":"))}))
    if not claim.get("ok"):
        _store_update(post_id, claimed=None)
        return _refuse("cannot_verify", "The card changed while sending (another tap or answer): nothing was sent. "
                                        "Check the card.")
    status, requester = _request("GET", f"{base}/api/v4/users/{snd.get('by') or person_id}", token, None, timeout_s=10)
    who = (requester or {}).get("username") or "person"
    status, dm = _request("POST", f"{base}/api/v4/channels/direct", token, [me["id"], user["id"]], timeout_s=10)
    sent = False
    if status in (200, 201) and isinstance(dm, dict) and dm.get("id"):
        status, post = _request("POST", f"{base}/api/v4/posts", token,
                                {"channel_id": dm["id"], "message": f"{text}\n\n— от @{who}"}, timeout_s=15)
        sent = status in (200, 201)
    _store_update(post_id, sent=sent, **({} if sent else {"claimed": None}))
    res = (f"✓ Отправлено @{user['username']}" if lang == "ru" else f"✓ Sent to @{user['username']}") if sent \
        else ("✕ Не отправлено" if lang == "ru" else "✕ Not sent")
    state["res"] = res
    widgets.relay_widget_update({"post_id": post_id, "public_data": json.dumps(state, ensure_ascii=False,
                                                                               separators=(",", ":"))})
    if sent:  # GENU-212: the caption says what happened (a long message keeps its whole text under it)
        done = (f"Сообщение для @{user['username']} отправлено" if lang == "ru" else
                f"Message to @{user['username']} sent")
        set_caption(post_id, done + (":\n\n" + quoted(text) if snd.get("L") else ""))
    return json.dumps({"ok": sent, "sent": sent, "to": user["username"], "card": res,
                       **({"next": "The confirm card now shows the outcome: that is the receipt, post no other card. "
                                   "Say it in a few words."} if sent else {}),
                       **({} if sent else {"error": "send_failed", "detail": "the server did not take the message"})},
                      ensure_ascii=False)


def _ask(base, token, person_id: str, channel: str, to: str, text: str) -> str:
    """The confirmation first: a card with the recipient and the whole text (GENU-201); nothing is sent now."""
    from . import _request
    from . import widget_genui as G, widget_templates as T, widgets
    if not to or not text:
        return _refuse("bad_args", "to (a username) and text are required")
    user = _user(base, token, to)
    if user is None:
        return _refuse("unknown_person", f"no user {to!r} on this server")
    shown = user.get("first_name") or user.get("nickname") or user["username"]
    lang = "ru" if re.search(r"[а-яё]", text, re.I) else "en"
    data = {"title": (f"Отправить сообщение @{user['username']}?" if lang == "ru" else
                      f"Send @{user['username']} a message?"),
            "rows": [{"label": "Кому" if lang == "ru" else "To", "value": f"{shown} (@{user['username']})"}],
            "message": text,
            "effect": ("Придёт от бота в личные сообщения, с подписью «от тебя»." if lang == "ru" else
                       "It arrives as a DM from the bot, signed as from you."),
            "confirm_label": "Отправить" if lang == "ru" else "Send", "lang": lang,
            "done_label": "Подтверждено" if lang == "ru" else "Confirmed"}
    if len(text) > POST_LIMIT:
        return _refuse("too_long", f"Longer than a Mattermost message ({len(text)} characters, at most {POST_LIMIT}): "
                                   "send it in two parts. Nothing was sent.")

    def draw(d):
        G._SENDING.on = True
        try:
            return T.build("confirm", d)
        finally:
            G._SENDING.on = False
    built, long_text = draw(data), False
    if not built["ok"] and any("px tall" in e or "characters" in e for e in built.get("errors") or []):
        # A message longer than the card can show (the budget only picks the layout): the post's own text carries
        # it whole, quoted, next to the card; the card shows its start and says where the rest is.
        long_text = True
        built = draw(dict(data, message=preview(text),
                          message_more="Текст целиком — ниже" if lang == "ru" else "The whole text is below"))
    if not built["ok"]:
        return json.dumps(built, ensure_ascii=False)
    caption = (built["caption"] + "\n\n" + quoted(text)) if long_text else built["caption"]
    status, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=10)
    tr, root = _topic()
    scope = {"to": user["id"], "tr": tr}
    replaced = _supersede(base, token, channel, (me or {}).get("id") or "", lang, scope) if status == 200 else []
    state = json.loads(built["public_data"])
    state["snd"] = {"to": user["id"], "h": _text_hash(text), "by": person_id, "tr": tr, "r": root,
                    **({"L": 1} if long_text else {})}
    post = {"html": built["html"], "caption": caption, "allow_queries": True, "queries": built["queries"],
            "public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":")), "snapshot": False,
            "_report": False}
    result = json.loads(widgets.relay_widget_post(post))
    if not result.get("ok"):
        return json.dumps(dict(result, sent=False), ensure_ascii=False)
    _store_update(result["post_id"], text=text, to=user["id"], by=person_id, ch=channel, at=time.time())
    return json.dumps({"ok": True, "sent": False, "confirm_post_id": result["post_id"],
                       **({"replaced": replaced} if replaced else {}),
                       "next": "Nothing is sent yet. End your turn in a few words; when the tap comes as "
                               "[relay_widget] … act:confirm, or they answer yes in words, call "
                               f"relay_message_send(confirm_post_id='{result['post_id']}') (the card keeps whom and "
                               "what; the tool checks their answer). On act:cancel or a no send nothing."},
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
