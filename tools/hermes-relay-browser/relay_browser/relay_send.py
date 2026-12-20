"""Messages to other people go through the person's confirmation, in code (docs/relay-inline-widgets.md §8; the
owner's rule and genui-principles ACT-2: sending something to other people is confirmed, small things are not).

- ``relay_message_send(to, text)`` posts a confirm card (who, the exact text) and sends nothing. The card's state
  keeps the recipient and a hash of the text.
- ``relay_message_send(to, text, confirm_post_id)`` sends only when that card was confirmed by the person's tap
  (recorded in the profile's ``send_cards.json`` by the tap bridge; the card's own ``done`` is never trusted, since
  widget tools could write it: GENU-302) or by a plain yes in their own latest message after the card (read here from
  Mattermost, never taken from the model), for exactly that recipient and text. It sends a DM from the bot, signed
  with the person's name, once (the DM post carries the card's id: a retry looks for it first, GENU-304), and writes
  the outcome on the card (sent / not sent), so the card never says "sending" forever.
- A new card replaces the open cards it supersedes in the same topic: the same recipient's, and, when the person's
  own message of this turn changes the recipient («нет, лучше Дейву»: read from Mattermost, GENU-301), the other
  recipients' cards of earlier turns. Editing one recipient's message in a later turn («для Дейва поменяй на 11:00»)
  leaves the other recipients' cards open (M1, 0.29.6). The cards of one turn («Бобу и Дейву») stay open together and
  one yes answers them; a yes that names them all («да, отправляй обоим») answers open cards of earlier turns too.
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


def _snd_of(post: dict) -> dict:
    w = (post.get("props") or {}).get("relay_widget")
    if not isinstance(w, dict) or '"snd"' not in str(w.get("public_data") or ""):
        return {}
    try:
        state = json.loads(w.get("public_data") or "{}")
    except ValueError:
        return {}
    return state.get("snd") or {} if isinstance(state, dict) else {}


def _same_turn(a: dict, b: dict) -> bool:
    """GENU-301: two message cards of one request («Бобу и Дейву»): posted in the same turn (the person's message that
    started it). A card without a turn (before 0.29.5) is never a sibling."""
    return bool(a.get("q")) and a.get("q") == b.get("q")


ALL_RE = re.compile(r"(?<![\wё])(обоим|обеим|оба|обе|всем|both|all)(?![\wё])", re.I)


def _said_yes(base, token, card: dict, person_id: str, names=(), topic_root: str | None = None) -> bool:
    """The person's own latest message in the card's topic after the card is a plain yes, and the bot asked nothing
    else since their previous message there (GENU-205: the yes answers this card). Only the card's thread counts: a
    question or a card in another thread is another conversation. The other cards of the same turn do not count; a
    later card for someone else (an earlier card of this topic left open) counts unless the yes names them all
    («да, отправляй обоим») or this card's recipient. Fails closed when the chat cannot be read."""
    posts = recent_posts(base, token, card["channel_id"], int(card["create_at"]) + 1)
    if posts is None:
        return False

    def here(p):
        return topic_root is None or (p.get("root_id") or "") == topic_root
    mine = [p for p in posts if p.get("user_id") == person_id and not p.get("type") and here(p)]
    if not mine:
        return False
    last = max(mine, key=lambda p: p["create_at"])
    # What the yes answers: the bot's posts in this thread since the person last spoke there (a question they
    # already answered, «Какой Дейв?» → «Ли», is not what this yes answers), and never before the card.
    since = max([int(card["create_at"])] + [p["create_at"] for p in mine if p["create_at"] < last["create_at"]])
    between = [p for p in posts if p.get("user_id") == card.get("user_id") and since < p["create_at"]
               < last["create_at"] and p.get("id") != card.get("id") and here(p)]
    mine_snd = card.get("snd") or {}
    words = str(last.get("message") or "")
    names_this = any(_is_name(w, names) for w in re.findall(r"[\wё]+", words.lower()))
    for p in between:
        w = (p.get("props") or {}).get("relay_widget")
        other = _snd_of(p)
        # «Бобу и Дейву»: the cards of one turn are answered together. Another topic's message card is not part of
        # this conversation. A later card for another recipient is answered with this one only by a yes for both.
        sibling = bool(other) and (_same_turn(other, mine_snd) or (other.get("tr") or "") != (mine_snd.get("tr") or "")
                                   or (other.get("to") != mine_snd.get("to") and (bool(ALL_RE.search(words))
                                                                                  or names_this)))
        if not sibling and ((isinstance(w, dict) and w.get("allow_queries"))
                            or str(p.get("message") or "").rstrip().endswith("?")):
            return False
    return is_yes(words, names)


STORE_RE = re.compile(r"send_cards\.(json|tmp)", re.I)
STORE_GUARD_MESSAGE = ("Refused: send_cards.json holds the person's answers to message cards and is written only by "
                       "the plugin. A message goes with relay_message_send after their tap or yes.")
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
REPLACED_CAPTION = {"ru": "Этот вариант не отправлен.", "en": "This version was not sent."}  # GENU-309: not the card's line
CANCELLED = {"ru": "Отменено, не отправлено", "en": "Cancelled, not sent"}
CANCELLED_UNKNOWN = {"ru": "Отменено; сообщение могло уже уйти", "en": "Cancelled; the message may have gone already"}
EXPIRED = {"ru": "Устарело, не отправлено", "en": "Expired, not sent"}
MM_POST_MAX = 16383  # Mattermost's own limit for a post's text (the caption with its quoted message too)
CLAIM_TTL_S = 60  # a send that started this long ago and never finished (a crash) may be tried again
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


def _supersedes(new: dict, old: dict) -> bool:
    """Whether a newer card replaces an older one: same topic, and the same recipient, or another recipient's card of
    an earlier turn when the new card changed the recipient (``x``: GENU-301, «нет, лучше Дейву» closes Bob's card;
    M1: «для Дейва поменяй на 11:00» keeps Bob's). «Бобу и Дейву» in one turn keeps both. Another topic's card stays
    open. A card without ``x`` (0.29.5) replaced every earlier turn's card."""
    if (new.get("tr") or "") != (old.get("tr") or ""):
        return False
    if new.get("to") == old.get("to"):
        return True
    return not _same_turn(new, old) and bool(new.get("x", 1))


# GENU-301/M1: the person's own message of this turn changes the recipient: a «no» or a «rather / instead / only»
# word, and no «also / both» word. Only asked when the new card is for someone with no open card in the topic while
# another recipient's card of an earlier turn is open («и Дейву тоже» adds, «Ли» answers «Какой Дейв?»).
CHANGE_RE = re.compile(r"(^\W*(нет|не|no|nope|not)(?![\wё])|(?<![\wё])(лучше|вместо|только|лишь|передумал\w*|а не|"
                       r"instead|rather|only|just|actually)(?![\wё]))", re.I)
ADD_RE = re.compile(r"(?<![\wё])(тоже|ещё|еще|также|обоим|обеим|оба|обе|всем|also|too|both|as well)(?![\wё])", re.I)


def is_recipient_change(words: str) -> bool:
    words = " ".join(str(words or "").split())
    return bool(CHANGE_RE.search(words)) and not ADD_RE.search(words)


def set_caption(post_id: str, message: str) -> bool:
    """The post's message (the caption under a card), edited to match a settled card (GENU-102)."""
    from . import _credentials, _request
    base, token = _credentials()
    if not (base and token and post_id and str(message or "").strip()):
        return False
    status, _ = _request("PUT", f"{base}/api/v4/posts/{post_id}/patch", token,
                         {"message": str(message)[:POST_LIMIT]}, timeout_s=10)
    return status == 200


def _write_state(post_id: str, state: dict, if_update_at=None) -> dict:
    """A message card's state, written by the plugin (the model's widget tools cannot: GENU-302)."""
    from . import widgets
    args = {"post_id": post_id, "public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":"))}
    if if_update_at is not None:
        args["if_update_at"] = if_update_at
    with widgets.plugin_write():
        return json.loads(widgets.relay_widget_update(args))


def _username(base, token, user_id: str) -> str:
    u = _user(base, token, user_id) if user_id else None
    return (u or {}).get("username") or str(user_id or "?")


def _supersede(base, token, channel: str, bot_id: str, lang: str, scope: dict, read_turn) -> list[dict]:
    """Closes the open confirm cards this new one replaces (GENU-101/301): the same topic's cards of the same
    recipient, and other recipients' cards of earlier turns only when the person's message of this turn changes the
    recipient (``read_turn()``, read only when it matters; None when it could not be read: then they close too, and
    the result names them so the model can post them again). Sets ``scope["x"]``. Returns [{card, to, why}]."""
    cards = [c for c in _send_cards(base, token, channel, bot_id) or [] if _is_open(c["state"])
             and (c["state"]["snd"].get("tr") or "") == scope["tr"]]
    others = [c for c in cards if c["state"]["snd"].get("to") != scope["to"]
              and not _same_turn(scope, c["state"]["snd"])]
    had_card = any(c["state"]["snd"].get("to") == scope["to"] for c in cards)
    turn_words = read_turn() if others and not had_card else ""
    scope["x"] = int(bool(others) and not had_card and (turn_words is None or is_recipient_change(turn_words)))
    closed = []
    for card in cards:
        old = card["state"]["snd"]
        if not _supersedes(scope, old):
            continue
        state = dict(card["state"], closed=REPLACED[lang])
        answer = _write_state(card["id"], state, card["update_at"])
        if answer.get("ok"):
            set_caption(card["id"], REPLACED_CAPTION[lang])
            why = ("same_person" if old.get("to") == scope["to"] else
                   "recipient_change" if turn_words is not None else "earlier_turn")
            closed.append({"card": card["id"], "to": "@" + _username(base, token, old.get("to")), "why": why})
        else:
            logger.warning("relay_browser: a replaced confirm card could not be closed: %s", str(answer)[:200])
    return closed


def _json_state(current) -> dict:
    try:
        state = json.loads((current or {}).get("public_data") or "{}")
    except ValueError:
        return {}
    return state if isinstance(state, dict) else {}


# The texts of the confirm cards, kept in the profile (the card's state is 1024 bytes: GENU-203), the person's
# answer to each (a tap, recorded by the tap bridge: GENU-302) and whether it went.
_STORE_LOCK = threading.Lock()


def _store_path():
    from pathlib import Path
    from . import _profile_home, screen_offers
    home = screen_offers._HOME or _profile_home()
    return (Path(home) / "relay_browser" / "send_cards.json") if home else None


def _store_load(path) -> dict:
    try:
        data = json.loads(path.read_text()) if path and path.exists() else {}
    except (OSError, ValueError):
        data = {}
    return data if isinstance(data, dict) else {}


def _store_save(path, data: dict) -> None:
    cutoff = time.time() - 30 * 86400
    data = {k: v for k, v in data.items() if isinstance(v, dict) and float(v.get("at") or 0) >= cutoff}
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False))
    tmp.replace(path)


def _store_get(post_id: str) -> dict:
    return _store_load(_store_path()).get(post_id) or {}


def _store_update(post_id: str, **values) -> dict:
    """Updates one card's record and returns it as it was before (under a lock)."""
    path = _store_path()
    if path is None:
        return {}
    with _STORE_LOCK:
        data = _store_load(path)
        before = dict(data.get(post_id) or {})
        data[post_id] = dict(before, **values)
        data[post_id].setdefault("at", time.time())
        _store_save(path, data)
        return before


def _store_claim(post_id: str) -> str:
    """Claims a card for one send attempt (GENU-202/304): 'ok', 'sent' (it went already) or 'busy' (a send runs)."""
    path = _store_path()
    if path is None:
        return "busy"
    with _STORE_LOCK:
        data = _store_load(path)
        rec = dict(data.get(post_id) or {})
        if rec.get("sent"):
            return "sent"
        if rec.get("claimed") and time.time() - float(rec["claimed"]) < CLAIM_TTL_S:
            return "busy"
        rec.update(claimed=time.time(), tries=int(rec.get("tries") or 0) + 1)
        rec.setdefault("at", time.time())
        data[post_id] = rec
        _store_save(path, data)
        return "ok"


def note_tap(post_id: str, person: str, act: str) -> None:
    """The person's tap on a message card, recorded by the tap bridge (widget_templates.answer_tap): the only tap a
    send trusts (GENU-302: the card's state can be written by widget tools; this file cannot)."""
    if post_id and person and act in ("confirm", "cancel"):
        _store_update(post_id, tap=person, tap_act=act, tap_at=time.time())


def _topic() -> tuple[str, str]:
    """(a short key of this turn's topic, the topic's thread root as Mattermost writes it in a reply's root_id)."""
    from . import _session, screen_offers
    topic = screen_offers._where()[1] or ""
    return hashlib.sha1(topic.encode()).hexdigest()[:10], _session("HERMES_SESSION_THREAD_ID") or ""


def _turn(base, token, channel: str, person_id: str, root: str) -> str:
    """The person's message that started this turn (GENU-301: the cards of one turn are siblings): the session's
    message id, else their latest message in the topic."""
    from . import _session
    q = (_session("HERMES_SESSION_MESSAGE_ID") or "").strip()
    if q:
        return q[:26]
    posts = recent_posts(base, token, channel, int(time.time() * 1000) - 6 * 3600 * 1000, pages=1) or []
    mine = [p for p in posts if p.get("user_id") == person_id and not p.get("type")
            and (not root or (p.get("root_id") or p.get("id")) == root)]
    return max(mine, key=lambda p: p["create_at"])["id"][:26] if mine else ""


def _turn_words(base, token, channel: str, person_id: str, q: str):
    """The text of the person's message that started this turn (M1: whether it changes the recipient), or None when
    it cannot be read (a tap's turn, a server error)."""
    from . import _request
    if not re.fullmatch(r"[a-z0-9]{26}", q or ""):
        return None
    status, post = _request("GET", f"{base}/api/v4/posts/{q}", token, None, timeout_s=10)
    if status != 200 or not isinstance(post, dict) or post.get("user_id") != person_id \
            or post.get("channel_id") != channel or post.get("type"):
        return None
    return str(post.get("message") or "")


def _refuse(error: str, detail: str, **extra) -> str:
    return json.dumps(dict({"ok": False, "error": error, "sent": False, "detail": detail}, **extra), ensure_ascii=False)


def _lang(text: str) -> str:
    return "ru" if re.search(r"[а-яё]", str(text or ""), re.I) else "en"


def _find_sent(base, token, dm_id: str, card_id: str, since_ms: int):
    """Whether the DM already has this card's message (its post carries the card's id): True / False, None when the
    DM cannot be read (GENU-304: a retry or a timeout looks before it sends again)."""
    posts = recent_posts(base, token, dm_id, since_ms, pages=2)
    if posts is None:
        return None
    return any((p.get("props") or {}).get("relay_send_card") == card_id for p in posts)


def _close(post_id: str, state: dict, update_at, why: str) -> bool:
    answer = _write_state(post_id, dict(state, closed=why), update_at)
    if answer.get("ok"):
        set_caption(post_id, why + ".")
    return bool(answer.get("ok"))


def _send(args: dict) -> str:
    from . import _credentials, _request, _target
    from . import widgets
    to, text = str(args.get("to") or "").strip(), str(args.get("text") or "")
    base, token = _credentials()
    person_id, channel, problem = _target()
    if problem or not (base and token):
        return json.dumps({"ok": False, "error": "no_chat", "detail": problem or "no Mattermost credentials"})
    post_id = str(args.get("confirm_post_id") or "").strip()
    if not post_id:
        return _ask(base, token, person_id, channel, to, text.strip())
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
    lang = _lang(record.get("text") or text)
    if record.get("sent"):
        return _refuse("already_sent", "This card's message went already (" + str(state.get("res") or "sent") +
                       "): nothing more was sent.", sent_before=True)
    if args.get("cancel") in (True, "true", "1", 1):  # GENU-308: a no in words closes the card
        if state.get("closed"):
            return json.dumps({"ok": True, "sent": False, "cancelled": True, "note": "the card was closed already"})
        if record.get("outcome") == "unknown":  # the last try may have gone: never say «not sent»
            if not _close(post_id, state, current.get("update_at"), CANCELLED_UNKNOWN[lang]):
                return _refuse("cannot_verify", "The card changed meanwhile: look at it again.")
            return json.dumps({"ok": True, "sent": None, "cancelled": True, "may_have_gone": True,
                               "next": "The card is closed and will not be tried again, but the last try may have "
                                       "reached them (the server did not answer). Say so in a few words: it may "
                                       "have gone already."}, ensure_ascii=False)
        if not _close(post_id, state, current.get("update_at"), CANCELLED[lang]):
            return _refuse("cannot_verify", "The card changed meanwhile: look at it again.")
        return json.dumps({"ok": True, "sent": False, "cancelled": True,
                           "next": "The card says it was cancelled. Say it in a few words, or nothing."},
                          ensure_ascii=False)
    if state.get("closed"):
        return _refuse("replaced", "That card was replaced by a newer one (or closed): nothing is sent from it. Use "
                                   "the newest card's id, or post a new confirmation.")
    if time.time() * 1000 - int(card_post.get("create_at") or 0) > SEND_CARDS_WINDOW_MS:  # GENU-308
        _close(post_id, state, current.get("update_at"), EXPIRED[lang])
        return _refuse("expired", "That card is older than a week: nothing was sent. Post a new confirmation if they "
                                  "still want it.")
    confirmed_text = record.get("text")
    if not confirmed_text:
        return _refuse("cannot_verify", "The card's text is not kept in this profile: nothing was sent. Post a new "
                                        "confirmation with relay_message_send(to, text).")
    if text.strip() and text.strip() != confirmed_text.strip():  # GENU-305: exactly the card's text, or none
        return _refuse("not_what_was_confirmed", "The text differs from the card's: post a new confirmation with "
                                                 "relay_message_send(to, text), or pass confirm_post_id alone.")
    if record.get("to") != snd.get("to") or (record.get("by") and snd.get("by") and record["by"] != snd["by"]):
        return _refuse("not_what_was_confirmed", "The card's recipient differs from the one this profile kept for "
                                                 "it: nothing was sent. Post a new confirmation.")
    text = confirmed_text
    user = _user(base, token, to or str(snd.get("to") or ""))
    if user is None:
        return _refuse("unknown_person", f"no user {to!r} on this server")
    if snd.get("to") != user["id"] or snd.get("h") != _text_hash(text):
        return _refuse("not_what_was_confirmed", "The recipient or the text differ from the confirmed card: post a "
                                                 "new confirmation with relay_message_send(to, text).")
    status, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=10)
    cards = _send_cards(base, token, channel, (me or {}).get("id") if status == 200 else "")
    mine = next((c for c in cards or [] if c["id"] == post_id), None)
    if cards is None or mine is None:  # GENU-202: fail closed
        return _refuse("cannot_verify", "The chat could not be read to check that this is the newest card: nothing "
                                        "was sent. Try again in a moment, or post a new confirmation.")
    if any(c["create_at"] > mine["create_at"] and _supersedes(c["state"]["snd"], snd) for c in cards):
        return _refuse("not_newest", "A newer confirm card replaces this one: only the newest one can send. Nothing "
                                     "was sent.")
    # GENU-302: the person's answer is their tap as the tap bridge recorded it, or their own yes read here; never the
    # card's state (widget tools could write it).
    tap_act, by = record.get("tap_act"), snd.get("by") or person_id
    if tap_act == "cancel" or state.get("done") == "cancel":
        return _refuse("not_confirmed", "They cancelled this card: send nothing.")
    confirmed = (tap_act == "confirm" and record.get("tap") == by) or bool(record.get("yes"))
    if not confirmed and tap_act is None and _said_yes(
            base, token, dict(card_post, user_id=mine["user_id"], snd=snd), person_id,
            (user.get("username"), user.get("first_name"), user.get("nickname")), snd.get("r")):
        confirmed = True  # a yes in words to this card, read from the person's own message
        _store_update(post_id, yes=time.time())
    if not confirmed:
        return _refuse("not_confirmed", "The person has not confirmed that card (a tap on Send, or a plain yes as "
                                        "their next message). Send nothing; wait for their answer.")
    # Claim the card before sending (GENU-202): the store (one process) and the card's state (if_update_at) both.
    claim = _store_claim(post_id)
    if claim == "sent":
        return _refuse("already_sent", "This card's message went already: nothing more was sent.", sent_before=True)
    if claim == "busy":
        return _refuse("in_progress", "This card is being sent right now: wait for that, do not call again.")
    state["done"] = "confirm"
    state["res"] = "Отправляю…" if lang == "ru" else "Sending…"
    if not _write_state(post_id, state, current.get("update_at")).get("ok"):
        _store_update(post_id, claimed=None)
        return _refuse("cannot_verify", "The card changed while sending (another tap or answer): nothing was sent. "
                                        "Check the card.")
    status, requester = _request("GET", f"{base}/api/v4/users/{by}", token, None, timeout_s=10)
    who = (requester or {}).get("username") or "person"
    status, dm = _request("POST", f"{base}/api/v4/channels/direct", token, [me["id"], user["id"]], timeout_s=10)
    outcome = "failed"  # sent | failed | unknown
    if status in (200, 201) and isinstance(dm, dict) and dm.get("id"):
        since = int(card_post.get("create_at") or 0)
        found = _find_sent(base, token, dm["id"], post_id, since) if record.get("tries") else False
        if found is None:
            outcome = "unknown"  # a retry that cannot look first sends nothing
        elif found:
            outcome = "sent"
        else:
            # GENU-304: the post names its card (props) and Mattermost dedupes the pending id, so a retry or a
            # timed-out attempt never sends twice.
            status, post = _request("POST", f"{base}/api/v4/posts", token,
                                    {"channel_id": dm["id"], "message": f"{text}\n\n— от @{who}",
                                     "pending_post_id": f"relay-send-{post_id}",
                                     "props": {"relay_send_card": post_id}}, timeout_s=15)
            if status in (200, 201):
                outcome = "sent"
            else:  # a timeout or an error after the server may have taken it: look before saying no
                found = _find_sent(base, token, dm["id"], post_id, since)
                outcome = "sent" if found else ("unknown" if found is None else "failed")
    sent = outcome == "sent"
    _store_update(post_id, sent=sent, claimed=None, outcome=outcome)
    name = user["username"]
    res = {"sent": f"✓ Отправлено @{name}" if lang == "ru" else f"✓ Sent to @{name}",
           "failed": "✕ Не отправлено" if lang == "ru" else "✕ Not sent",
           "unknown": ("⚠ Не удалось проверить, ушло ли" if lang == "ru" else "⚠ Could not check that it went")}[outcome]
    state["res"] = res
    _write_state(post_id, state)
    # GENU-212/307: the caption says what happened, and a long message keeps its whole text under it either way.
    head = {"sent": (f"Сообщение для @{name} отправлено" if lang == "ru" else f"Message to @{name} sent"),
            "failed": (f"Сообщение для @{name} не отправлено" if lang == "ru" else f"Message to @{name} not sent"),
            "unknown": (f"Не знаю, ушло ли сообщение для @{name}" if lang == "ru" else
                        f"Not sure the message to @{name} went")}[outcome]
    set_caption(post_id, head + (":\n\n" + quoted(text) if snd.get("L") else "."))
    if sent:
        return json.dumps({"ok": True, "sent": True, "to": name, "card": res,
                           "next": "The card now shows it was sent: that is the receipt, post no other card. Reply in "
                                   "a few words that say what happened («Отправил Бобу»), or [SILENT]; never a bare "
                                   "«Готово»."}, ensure_ascii=False)
    if outcome == "unknown":
        return _refuse("send_unknown", "The server did not answer and the recipient's chat could not be checked: it "
                                       "may have gone. Post no new card; call relay_message_send(confirm_post_id) "
                                       "with this card again in a minute: it looks in their chat before sending.",
                       card=res)
    return _refuse("send_failed", "The server did not take the message: nothing went. This card can be tried again: "
                                  "call relay_message_send(confirm_post_id) with it once more (no new card), or tell "
                                  "the person.", card=res)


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
    lang = _lang(text)
    status, requester = _request("GET", f"{base}/api/v4/users/{person_id}", token, None, timeout_s=10)
    # GENU-309: the effect line shows the signature that is appended, literally («— от @carol»)
    signed = (f"«— от @{requester['username']}»" if status == 200 and (requester or {}).get("username") else
              ("«от тебя»" if lang == "ru" else "as from you"))
    data = {"title": (f"Отправить сообщение @{user['username']}?" if lang == "ru" else
                      f"Send @{user['username']} a message?"),
            "rows": [{"label": "Кому" if lang == "ru" else "To", "value": f"{shown} (@{user['username']})"}],
            "message": text,
            "effect": (f"Придёт от бота в личные сообщения, с подписью {signed}." if lang == "ru" else
                       f"It arrives as a DM from the bot, signed {signed}."),
            "confirm_label": "Отправить" if lang == "ru" else "Send", "lang": lang,
            "done_label": "Подтверждено, ещё не отправлено" if lang == "ru" else "Confirmed, not sent yet"}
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
    if len(caption) > MM_POST_MAX - 40:  # every line quoted: the caption (and the sent one) must fit a post too
        return _refuse("too_long", f"With its quote this message is longer than a Mattermost post ({len(caption)} "
                                   f"characters, at most {MM_POST_MAX - 40}): send it in two parts. Nothing was sent.")
    status, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=10)
    tr, root = _topic()
    scope = {"to": user["id"], "tr": tr, "q": _turn(base, token, channel, person_id, root), "x": 1}
    replaced = (_supersede(base, token, channel, (me or {}).get("id") or "", lang, scope,
                           lambda: _turn_words(base, token, channel, person_id, scope["q"])) if status == 200 else [])
    state = json.loads(built["public_data"])
    state["snd"] = {"to": user["id"], "h": _text_hash(text), "by": person_id, "tr": tr, "r": root,
                    **({"q": scope["q"]} if scope["q"] else {}), "x": scope["x"], **({"L": 1} if long_text else {})}
    post = {"html": built["html"], "caption": caption, "allow_queries": True, "queries": built["queries"],
            "public_data": json.dumps(state, ensure_ascii=False, separators=(",", ":")), "snapshot": False,
            "_report": False}
    with widgets.plugin_write():
        result = json.loads(widgets.relay_widget_post(post))
    if not result.get("ok"):
        return json.dumps(dict(result, sent=False), ensure_ascii=False)
    _store_update(result["post_id"], text=text, to=user["id"], by=person_id, ch=channel, at=time.time())
    others = [r["to"] for r in replaced if r["why"] == "earlier_turn"]
    repost = (f"The card(s) for {', '.join(others)} from an earlier turn were closed by this one: if the person still "
              "wants them, post them again now with relay_message_send(to, text) (in this turn they stay open with "
              "this card). " if others else "")
    return json.dumps({"ok": True, "sent": False, "confirm_post_id": result["post_id"],
                       **({"replaced": replaced} if replaced else {}),
                       "next": repost + "Nothing is sent yet. End your turn in a few words; when the tap comes as "
                               "[relay_widget] … act:confirm, or they answer yes in words, call "
                               f"relay_message_send(confirm_post_id='{result['post_id']}') (the card keeps whom and "
                               "what; the tool checks their answer). On act:cancel send nothing; on a no in words call "
                               f"relay_message_send(confirm_post_id='{result['post_id']}', cancel=true)."},
                      ensure_ascii=False)


SCHEMA_DESC = ("Send a message to another person (a Mattermost user) for the person you talk to. The only way to "
               "message others: first call it with to and text, which shows them a confirm card and sends nothing; "
               "after their act:confirm tap or a yes in words call it with confirm_post_id alone (it checks); after a no "
               "in words, with confirm_post_id and cancel=true. Never send with scripts or the bot's token.")


def pre_tool_call(tool_name: str = "", args=None, **_kw):
    """Refuses scripts that reach the Mattermost API with the bot's token (messaging people goes through the card)."""
    try:
        if tool_name not in ("terminal", "execute_code", "write_file", "patch") or not isinstance(args, dict):
            return None
        text = " ".join(str(args.get(k) or "") for k in ("command", "code", "content", "new_string", "patch", "path"))
        if STORE_RE.search(text):  # GENU-302: the person's answers to message cards are written by the plugin only
            logger.info("relay_browser: refused a %s call that touches send_cards.json", tool_name)
            return {"action": "block", "message": STORE_GUARD_MESSAGE}
        if TOKEN_RE.search(text):
            logger.info("relay_browser: refused a %s call that messages through the Mattermost API", tool_name)
            return {"action": "block", "message": GUARD_MESSAGE}
    except Exception as e:  # a broken guard must not take the terminal down with it
        logger.warning("relay_browser send guard failed open: %s", e)
    return None


def _send_schema() -> dict:
    from . import _schema
    return _schema("relay_message_send", SCHEMA_DESC,
                   {"to": {"type": "string", "description": "The recipient's username (bob or @bob)"},
                    "text": {"type": "string", "description": "The message, exactly as it will go"},
                    "confirm_post_id": {"type": "string",
                                        "description": "The confirm card's post id, after the person's act:confirm "
                                                       "tap or yes"},
                    "cancel": {"type": "boolean",
                               "description": "With confirm_post_id: they said no in words; closes the card, sends "
                                              "nothing"}},
                   [])


SEND_SCHEMA = _send_schema()  # module level: the deploy script compares tool schemas between versions


def register(ctx) -> None:
    ctx.register_tool(name="relay_message_send", toolset=TOOLSET, emoji="✉️", handler=relay_message_send,
                      schema=SEND_SCHEMA)
    ctx.register_hook("pre_tool_call", pre_tool_call)
