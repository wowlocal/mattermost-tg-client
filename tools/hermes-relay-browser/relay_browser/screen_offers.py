"""Offers to put something on the person's screen (the ``screen_offer`` template, docs/relay-inline-widgets.md §8):
the owner's rule is «своевременно предлагать добавить виджеты на экран, если это реально полезно», never silently, at
most once per topic, and a «не надо» is final.

- **One key per thing, made here** (``offer_key``), never the model's name for it: a currency pair from the currency
  names or codes in the preview (``fx:USD-RUB``), a tracking or order number (``track:0123456-0001``), a countdown's
  date (``countdown:01-15``), else the preview's title normalised. The same function keys the tiles already on the
  Hub and the Home Screen, so "already there" is checked against what is really on the screen.
- **Memory** in ``relay_browser/screen_offers.json`` (at most 2000 topics, oldest dropped): ``topics`` (topic → the
  offer posted there: key, post, when) and ``answers`` (person → key → added | declined, when). Refused before
  posting: a second offer in a topic; a key declined in the last ``DECLINE_DAYS``; a key added in the last
  ``ADDED_DAYS``; a key whose tile is on the Hub or the Home Screen now.
- **Answers**: a tap (``act:add`` / ``act:no``, recorded by widget_templates.answer_tap without a model) or words
  (the model calls ``relay_widget_template(name='screen_offer', data={answer: 'add' | 'no'})``, which marks the card
  and records it). Closing a card (``closed``) records nothing: it is not a decline.
- **The answer first, the offer after it**: the card is posted by a background thread once the bot's reply to the
  turn is in the chat (or after ``AFTER_REPLY_WAIT_S``), so the person reads the answer before the offer.

Everything fails open: a broken file or an unreachable server never stops a reply; it only stops remembering.
"""

from __future__ import annotations

import contextvars
import json
import logging
import re
import threading
import time
import urllib.parse
from pathlib import Path

logger = logging.getLogger(__name__)

DECLINE_DAYS = 30
ADDED_DAYS = 30
MAX_ENTRIES = 2000
AFTER_REPLY_WAIT_S = 60.0
_lock = threading.Lock()

# MARK: the key

CURRENCIES = [  # code, words that name it (lower case, stems for Russian)
    ("USD", ("usd", "доллар", "dollar", "$")), ("EUR", ("eur", "евро", "euro", "€")),
    ("CNY", ("cny", "юан", "yuan", "rmb", "¥")), ("GBP", ("gbp", "фунт", "pound", "£")),
    ("JPY", ("jpy", "иен", "йен", "yen")), ("KZT", ("kzt", "тенге", "tenge", "₸")),
    ("TRY", ("try", "лир", "lira", "₺")), ("GEL", ("gel", "лари", "lari", "₾")),
    ("AMD", ("amd", "драм", "dram", "֏")), ("BYN", ("byn", "белорусск",)),
    ("BTC", ("btc", "биткоин", "биткойн", "bitcoin", "₿")), ("ETH", ("eth", "эфириум", "ethereum")),
    ("USDT", ("usdt", "tether")), ("RUB", ("rub", "рубл", "ruble", "rouble", "₽")),
]
MONTHS = {"январ": 1, "феврал": 2, "март": 3, "апрел": 4, "ма": 5, "июн": 6, "июл": 7, "август": 8, "сентябр": 9,
          "октябр": 10, "ноябр": 11, "декабр": 12, "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
          "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12}
TRACK_RE = re.compile(r"\b([A-Z]{2}\d{9}[A-Z]{2}|\d{5,}(?:-\d{2,})*|[A-Z0-9]{10,})\b")


def _currencies(text: str) -> list[str]:
    found = []
    for code, words in CURRENCIES:
        pos = min((i for i in (text.find(w) for w in words) if i >= 0), default=-1)
        if pos >= 0:
            found.append((pos, code))
    codes = [c for _, c in sorted(found)]
    # The rouble is the quote, not the thing, whenever another currency is named («курс доллара … 90 ₽»).
    return [c for c in codes if c != "RUB"] + (["RUB"] if "RUB" in codes else [])


def _date(text: str) -> str | None:
    m = re.search(r"(\d{4})-(\d{2})-(\d{2})", text)
    if m:
        return f"{m.group(2)}-{m.group(3)}"
    m = re.search(r"\b(\d{1,2})[./](\d{1,2})\b", text)
    if m:
        return f"{int(m.group(2)):02d}-{int(m.group(1)):02d}"
    m = re.search(r"\b(\d{1,2})\s+([a-zа-яё]+)", text)
    if m:
        for stem, month in MONTHS.items():
            if m.group(2).startswith(stem) and (len(stem) > 2 or m.group(2) in ("мая", "май")):
                return f"{month:02d}-{int(m.group(1)):02d}"
    return None


def norm_subject(subject: str) -> str:
    return re.sub(r"[^a-z0-9а-яё]+", "-", str(subject or "").lower()).strip("-")[:40]


def offer_key(data: dict) -> str:
    """The canonical key of what an offer (or a tile) shows, from its preview and words: the same thing gets the same
    key however the model names it."""
    data = data or {}
    p = data.get("preview") if isinstance(data.get("preview"), dict) else {}
    raw = " ".join(str(x) for x in (p.get("title"), p.get("sub"), p.get("value"), data.get("title"),
                                    data.get("subject"), data.get("source")) if x)
    text = raw.lower()
    codes = _currencies(text)
    if codes and not re.search(r"(отпуск|до |countdown|осталось|заказ|order|посылк|parcel)", text):
        base = codes[0]
        quote = codes[1] if len(codes) > 1 else ("USD" if base in ("BTC", "ETH", "USDT") and "₽" not in text
                                                 else "RUB" if base != "RUB" else "USD")
        return f"fx:{base}-{quote}"
    track = TRACK_RE.search(raw)
    if track and re.search(r"(заказ|посылк|order|parcel|трек|track|доставк|delivery|ozon|wildberries|почта|dhl|cdek|"
                           r"сдэк|ups|fedex)", text):
        return "track:" + track.group(1).lower()
    if re.search(r"(до |осталось|отсч|countdown|days? (left|until)|дней|days)", text):
        date = _date(text)
        n = re.search(r"\b(\d{1,3})\s*(дн|день|days?)", text)
        if not date and n:  # «До отпуска · 26 дней»: the same day as «до 15 января» (GENU-108)
            date = time.strftime("%m-%d", time.localtime(time.time() + int(n.group(1)) * 86400))
        if date:
            return f"countdown:{date}"
    return "t:" + norm_subject(p.get("title") or data.get("subject") or data.get("title") or raw)


def tile_key(tile: dict) -> str:
    """The key of a tile already on the screen (a Hub widget or a Home Screen card), from its title and values."""
    fields = tile.get("fields") if isinstance(tile.get("fields"), dict) else {}
    return offer_key({"preview": {"title": tile.get("title") or "", "value": tile.get("line") or fields.get("value"),
                                  "sub": " ".join(str(v) for v in fields.values() if isinstance(v, (str, int, float)))},
                      "subject": tile.get("slug")})


# MARK: memory


_HOME: Path | None = None  # the profile's home, set when the plugin registers (set_home)


def set_home(home) -> None:
    """The profile's Hermes home, captured at registration: taps are answered on the widget worker's thread, where the
    session's home is not set and get_hermes_home() would name the default profile's (a live bot's) home."""
    global _HOME
    _HOME = Path(home) if home else None


def _file() -> Path | None:
    from . import _profile_home
    home = _HOME or _profile_home()
    return home / "relay_browser" / "screen_offers.json" if home is not None else None


def _load() -> dict:
    f = _file()
    try:
        if f is not None and f.exists():
            raw = json.loads(f.read_text())
            if isinstance(raw, dict):
                return {"topics": dict(raw.get("topics") or {}), "answers": dict(raw.get("answers") or {})}
    except Exception as e:
        logger.info("relay_browser: screen_offers.json unreadable: %s", e)
    return {"topics": {}, "answers": {}}


def _save(state: dict) -> None:
    f = _file()
    if f is None:
        return
    topics = state["topics"]
    if len(topics) > MAX_ENTRIES:
        for k in sorted(topics, key=lambda k: float((topics[k] or {}).get("at") or 0))[:len(topics) - MAX_ENTRIES]:
            topics.pop(k, None)
    try:
        f.parent.mkdir(parents=True, exist_ok=True)
        tmp = f.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, ensure_ascii=False))
        tmp.replace(f)
    except Exception as e:
        logger.info("relay_browser: screen_offers.json not written: %s", e)


def _where() -> tuple[str, str]:
    """(person, topic) of the current turn: the Mattermost person and the session key (one per topic)."""
    from . import _session, _target
    person, _, _ = _target()
    topic = _session("HERMES_SESSION_KEY") or (_session("HERMES_SESSION_CHAT_ID") + ":" +
                                               _session("HERMES_SESSION_THREAD_ID"))
    return person, topic


def on_screen() -> list[dict]:
    """The person's Hub tiles and Home Screen cards now, each with its key (best effort: [] when unreachable)."""
    out = []
    try:
        from . import hub
        for w in json.loads(hub.relay_hub_list({})).get("widgets") or []:
            out.append({"where": "hub", "title": w.get("title"), "key": tile_key(w)})
    except Exception as e:
        logger.info("relay_browser: Hub list for an offer failed: %s", e)
    try:
        from . import home_widgets
        for c in json.loads(home_widgets.relay_home_widget_list({})).get("cards") or []:
            out.append({"where": "home", "title": c.get("title"), "key": tile_key(c)})
    except Exception as e:
        logger.info("relay_browser: Home Screen list for an offer failed: %s", e)
    return out


def check(data: dict, live: bool = True) -> dict | None:
    """None when an offer may be posted now, else a refusal for the tool's result."""
    try:
        person, topic = _where()
        key = offer_key(data)
        with _lock:
            state = _load()
        seen = state["topics"].get(topic) if topic else None
        if seen:
            return {"ok": False, "error": "already_offered", "key": key,
                    "detail": "You already offered to put something on the screen in this topic. One offer per "
                              "topic: answer in text and do not offer again here."}
        answer = (state["answers"].get(person) or {}).get(key) if person else None
        if answer:
            age_days = (time.time() - float(answer.get("at") or 0)) / 86400
            if answer.get("answer") == "declined" and age_days < DECLINE_DAYS:
                return {"ok": False, "error": "declined_before", "key": key,
                        "detail": f"They said «не надо» to this ({key}) {int(age_days)} day(s) ago: do not offer it "
                                  "again and do not mention it."}
            if answer.get("answer") == "added" and age_days < ADDED_DAYS:
                return {"ok": False, "error": "already_on_screen", "key": key,
                        "detail": f"This ({key}) is already on their screen: do not offer it and do not touch that tile unless "
                                  "they ask; just answer."}
        if live:
            for tile in on_screen():
                if tile["key"] == key:
                    return {"ok": False, "error": "already_on_screen", "key": key, "tile": tile,
                            "detail": f"«{tile['title']}» is already on their {'Hub' if tile['where'] == 'hub' else 'Home Screen'}: "
                                      "do not offer it and do not touch that tile unless they ask; just answer."}
        return None
    except Exception as e:  # never stop a reply over the memory
        logger.info("relay_browser: screen offer check failed: %s", e)
        return None


def record_offer(key: str, post_id: str = "", topic: str | None = None, person: str | None = None) -> None:
    try:
        if topic is None or person is None:
            person, topic = _where()
        if not topic:
            return
        with _lock:
            state = _load()
            entry = dict(state["topics"].get(topic) or {}, at=time.time(), key=key, person=person)
            if post_id:
                entry["post"] = post_id
            state["topics"][topic] = entry
            _save(state)
    except Exception as e:
        logger.info("relay_browser: screen offer not recorded: %s", e)


def topic_offer() -> dict | None:
    """The offer posted in the current topic: {key, post?, at}."""
    try:
        _, topic = _where()
        with _lock:
            return (_load()["topics"].get(topic) or None) if topic else None
    except Exception:
        return None


def record_answer(key: str, person: str, answer: str) -> None:
    """answer: added | declined."""
    try:
        if not person or answer not in ("added", "declined") or not key:
            return
        with _lock:
            state = _load()
            state["answers"].setdefault(person, {})[key] = {"answer": answer, "at": time.time()}
            _save(state)
    except Exception as e:
        logger.info("relay_browser: screen offer answer not recorded: %s", e)


def answers_of(person: str) -> dict:
    with _lock:
        return dict(_load()["answers"].get(person) or {})


# MARK: the answer first, the offer after it


_PENDING: dict[str, list[dict]] = {}
_PENDING_LOCK = threading.Lock()


def reply_ready(topic: str, reply: str) -> None:
    """The turn of ``topic`` ended with ``reply`` (post_llm_call): its offers go out after exactly that reply."""
    with _PENDING_LOCK:
        waiting = _PENDING.pop(topic, [])
    for entry in waiting:
        entry["reply"] = reply or ""
        entry["ev"].set()


def _norm(text: str) -> str:
    return re.sub(r"[^\wё]+", "", str(text or "").lower())


def _reply_seen(since_ms: int, reply: str | None = None) -> bool:
    """Whether the bot posted a text reply (not a card, not a progress line) in this chat since ``since_ms``: this
    turn's reply when it is known (GENU-112: another topic's reply in the same DM does not count)."""
    from . import PLUGIN_ROOT, _credentials, _request, _target  # noqa: F401
    base, token = _credentials()
    _, channel, _ = _target()
    if not (base and token and channel):
        return True
    from .relay_send import recent_posts
    status, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=5)
    if status != 200:
        return False
    bot = (me or {}).get("id")
    for p in recent_posts(base, token, channel, since_ms, pages=1):
        props = p.get("props") or {}
        if (p.get("user_id") == bot and int(p.get("create_at") or 0) >= since_ms and (p.get("message") or "").strip()
                and "relay_widget" not in props and "relay_progress" not in props and not p.get("type")):
            if reply is None:
                return True
            head, msg = _norm(reply)[:40], _norm(p.get("message"))
            if head and (head in msg or msg[:40] in _norm(reply)):
                return True
    return False


def post_after_reply(post_args: dict, key: str, wait_s: float = AFTER_REPLY_WAIT_S) -> None:
    """Posts the offer card once the turn's reply is in the chat (or after ``wait_s``), on a thread that keeps this
    turn's session (contextvars), and records the post on the topic's offer."""
    since_ms = int(time.time() * 1000) - 500
    person, topic = _where()
    ctx = contextvars.copy_context()

    entry = {"ev": threading.Event(), "reply": None}
    with _PENDING_LOCK:
        _PENDING.setdefault(topic, []).append(entry)

    def run():
        try:
            deadline = time.time() + wait_s
            entry["ev"].wait(wait_s)  # the turn's end names its reply (post_llm_call)
            reply = entry["reply"] if entry["ev"].is_set() and entry["reply"] else None
            if reply is not None:
                deadline = max(deadline, time.time() + 20.0)
            while time.time() < deadline:
                try:
                    if _reply_seen(since_ms, reply):
                        break
                except Exception as e:
                    logger.info("relay_browser: waiting for the reply failed: %s", e)
                    break
                time.sleep(1.0)
            time.sleep(0.6)  # after the reply, not beside it
            from . import widgets
            result = widgets.relay_widget_post(dict(post_args, snapshot=False, _report=False))
            parsed = json.loads(result) if isinstance(result, str) else {}
            if parsed.get("post_id"):
                record_offer(key, parsed["post_id"], topic, person)
            else:
                logger.info("relay_browser: the offer card was not posted: %s", str(result)[:200])
        except Exception as e:
            logger.warning("relay_browser: posting the offer after the reply failed: %s", e)

    threading.Thread(target=lambda: ctx.run(run), name="relay-screen-offer", daemon=True).start()


# MARK: live sources (GENU-209/306)

# What this conversation's tools reached: the hosts of the pages and APIs they fetched (in the call's arguments, and a
# fetch's own URL fields in its result), the apps they touched and the other tools they used. A screen offer's source
# must be one of them: a place the bot read the value from in this conversation and can read again. Prose is not
# parsed for keywords: «трек-номер», «приложение Ozon» or «ozon.ru» name no place the bot read. A search that merely
# mentions a domain (its query or its hits), the plugin's own tools (a refusal's text, an offer card's own source)
# and tools that read docs or memory reach no host.
_TOUCHED: dict[str, dict] = {}
_TOUCHED_LOCK = threading.Lock()
TOUCH_TTL_S = 6 * 3600
HOST_RE = re.compile(r"(?<![@\w.-])((?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,24})(?![\w-])", re.I)
FILE_TLDS = {"md", "py", "js", "mjs", "ts", "json", "yaml", "yml", "txt", "html", "htm", "css", "png", "jpg", "jpeg",
             "gif", "svg", "sh", "log", "db", "csv", "xml", "pdf", "zip", "lock", "toml", "ini", "cfg", "env", "swift",
             "go", "rs", "java", "kt", "plist", "jsonl", "tmp", "bak", "sqlite", "local"}
GENERIC_TOOLS = {"terminal", "execute_code", "web_search", "web_extract", "web_fetch", "read_file", "write_file",
                 "patch", "search_files", "skill_view", "skill_manage", "skills_list", "tool_describe", "tool_search",
                 "tool_call", "memory", "todo", "clarify", "session_search", "delegate_task", "process", "cronjob",
                 "send_message", "vision_analyze", "image_generate", "text_to_speech"}


# Tools whose arguments and results never name a place the bot fetched from.
NO_HOST_TOOLS = {"web_search", "skill_view", "skill_manage", "skills_list", "tool_describe", "tool_search", "memory",
                 "todo", "clarify", "session_search", "delegate_task", "cronjob", "send_message", "read_file",
                 "write_file", "patch", "search_files", "vision_analyze", "image_generate", "text_to_speech"}
# Tools that fetch: their result's own URL fields (after redirects) count, never the page's text.
FETCH_TOOLS = {"web_extract", "web_fetch"}
URL_KEYS = {"url", "final_url", "current_url", "redirected_url"}


def _result_urls(result, depth: int = 0) -> str:
    """The URL fields of a fetch tool's JSON result (its own address, not the links on the page)."""
    if depth == 0 and isinstance(result, str):
        try:
            result = json.loads(result)
        except ValueError:
            return ""
    if depth > 3:
        return ""
    if isinstance(result, dict):
        return " ".join([str(v) for k, v in result.items() if k in URL_KEYS and isinstance(v, str)] +
                        [_result_urls(v, depth + 1) for k, v in result.items() if isinstance(v, (dict, list))])
    if isinstance(result, list):
        return " ".join(_result_urls(v, depth + 1) for v in result[:50])
    return ""


def _hosts(text: str) -> set[str]:
    return {h.lower() for h in HOST_RE.findall(text or "") if h.rsplit(".", 1)[-1].lower() not in FILE_TLDS}


def _touch_keys(session_id: str = "") -> set[str]:
    from . import _session
    try:
        topic = _where()[1]
    except Exception:
        topic = ""
    return {k for k in (_session("HERMES_SESSION_KEY"), str(session_id or ""), topic) if k}


def note_tool(tool_name: str, args, result, session_id: str = "") -> None:
    """Records what one tool call reached (the transform_tool_result hook: every tool, this plugin's or not)."""
    keys = _touch_keys(session_id)
    if not keys or not tool_name:
        return
    try:
        arg_text = json.dumps(args, ensure_ascii=False, default=str)[:20000] if args is not None else ""
    except (TypeError, ValueError):
        arg_text = str(args)[:20000]
    if tool_name in NO_HOST_TOOLS or tool_name.startswith("relay_"):
        hosts = set()
    else:
        hosts = _hosts(arg_text)
        if tool_name in FETCH_TOOLS or tool_name.startswith(("client_browser_", "browser_")):
            hosts |= _hosts(_result_urls(result if isinstance(result, (dict, list)) else str(result or "")[:20000]))
    tools = set() if tool_name in GENERIC_TOOLS or tool_name.startswith(("relay_", "client_browser_")) else {tool_name}
    apps = {str(args.get("app"))} if isinstance(args, dict) and args.get("app") else set()
    now = time.time()
    with _TOUCHED_LOCK:
        for k in [k for k, v in _TOUCHED.items() if now - v["at"] > TOUCH_TTL_S]:
            _TOUCHED.pop(k, None)
        for key in keys:
            entry = _TOUCHED.setdefault(key, {"at": now, "hosts": set(), "tools": set(), "apps": set()})
            entry["at"] = now
            entry["hosts"] |= hosts
            entry["tools"] |= tools
            entry["apps"] |= apps


def touched() -> dict:
    """What this conversation's tools reached (merged over the turn's keys)."""
    out = {"hosts": set(), "tools": set(), "apps": set()}
    now = time.time()
    with _TOUCHED_LOCK:
        for key in _touch_keys():
            entry = _TOUCHED.get(key)
            if entry and now - entry["at"] <= TOUCH_TTL_S:
                for k in out:
                    out[k] |= entry[k]
    return out


def live_source(source) -> str | None:
    """The place in ``source`` that this conversation's tools read (a host, an app id, a tool), or None."""
    if isinstance(source, dict):
        source = " ".join(str(v) for v in source.values() if v not in (None, ""))
    text = str(source or "")
    seen = touched()
    for host in sorted(_hosts(text)):
        for h in seen["hosts"]:
            if host == h or host.endswith("." + h) or h.endswith("." + host):
                return host
    words = set(re.findall(r"[a-z0-9][a-z0-9_.-]{2,63}", text.lower()))
    for name in sorted(words & {t.lower() for t in seen["tools"] | seen["apps"]}):
        return name
    return None


def on_tool_result(tool_name: str = "", args=None, result=None, session_id: str = "", **_kw):
    try:
        note_tool(tool_name, args, result, session_id)
    except Exception as e:  # never break a tool result
        logger.info("relay_browser: noting a tool's sources failed: %s", e)
    return None


def register(ctx) -> None:
    ctx.register_hook("transform_tool_result", on_tool_result)
