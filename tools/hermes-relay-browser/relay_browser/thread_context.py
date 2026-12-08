"""Thread context: the earlier posts of a Mattermost DM thread, for the first turn of the session that thread opens
(docs/relay-agent-browser.md, "Thread context").

Hermes keys a Mattermost session by thread: a reply in a thread (``root_id`` set) goes to the session
``...:dm:<channel>:<root id>``, while a top-level DM post goes to the DM's own session ``...:dm:<channel>`` (the
adapter makes a top-level post a thread root only outside DMs). With ``MATTERMOST_REPLY_MODE=thread`` the bot still
answers a top-level DM post inside a new thread, so the person's first reply under that answer starts a brand-new
session that saw neither their root post nor the bot's answer (2026-12-03: "where should I open the order history,
on Ozon...?" right after a Profi.ru request). With flat replies the same happens when the person replies in a thread.

With ``topic_sessions.py`` on, a thread a person starts with a top-level post is its session from that post, so this
finds nothing to tell (the first turn is the root post); it still matters for threads under the bot's own top-level
posts (an app task's card, a reminder), for topics started before the fix and with ``RELAY_BROWSER_TOPIC_SESSIONS=off``.

Until Hermes carries a thread's history itself, ``pre_llm_call`` on the first turn of a DM thread session (the session
has no history yet and the turn's post is a reply) reads the thread from Mattermost with the bot's token and returns
the posts before this one as a short fenced note. The note persists as the turn's ``api_content``, so it is told
once. Only the person's posts and this bot's own are told (webhooks and other bots are left out); the bot's tool
progress lines (Hermes' ``{emoji} {tool}...``, ``{emoji} {tool}: "…"``, ``{emoji} {verb} …``) and self-improvement
summaries are left out; a voice transcript echo (``🎙️ "..."``) is told as what the person said.
``RELAY_BROWSER_THREAD_CONTEXT=off`` (process environment or the profile's .env) turns it off, for a Hermes that
backfills threads itself.
"""

from __future__ import annotations

import hashlib
import logging
import re
import threading
import time
import unicodedata

logger = logging.getLogger(__name__)

# The note's budget: well under Hermes' hook-output spill threshold (hooks.output_spill.max_chars, 10000).
MAX_CHARS = 6000
PERSON_POST_CHARS = 800
BOT_POST_CHARS = 1500
MAX_POSTS = 60
# Every fetch of one turn shares this deadline; one request waits at most REQUEST_TIMEOUT_S.
DEADLINE_S = 4.0
REQUEST_TIMEOUT_S = 2.0
TRANSCRIPT_MARK = "\U0001F399"  # 🎙 (the gateway's transcript echo, with or without its variation selector)
TAG = "mattermost_thread"
# How long after a voice post its transcript echo may come (transcription takes seconds).
TRANSCRIPT_WINDOW_MS = 120_000
SWITCH = "RELAY_BROWSER_THREAD_CONTEXT"

# Hermes' progress lines (gateway/run_turn_progress.py, locales/en.yaml gateway.progress.*): tool_pending
# "{emoji} {tool}...", tool_head "{emoji} {tool}", tool_preview "{emoji} {tool}: \"{preview}\"", tool_verbose
# "{emoji} {tool}({keys})", each maybe followed by a repeat counter " (×N)"; and a friendly verb line
# "{emoji} {verb} {preview}" (display.verb.*). Tool names are snake_case identifiers.
_TOOL = r"[a-z][a-z0-9]*(?:_[a-z0-9]+)*"
_REPEAT = r"(?:\s*\(×\d+\))?"
_PROGRESS = [
    re.compile(rf"^{_TOOL}(?:\.\.\.|…){_REPEAT}$"),                      # tool_pending
    re.compile(rf"^{_TOOL}: [\"“].*{_REPEAT}$"),                          # tool_preview
    re.compile(rf"^{_TOOL}\(\[.*$"),                                      # tool_verbose
]
# tool_head ("{emoji} terminal") is a bare identifier: only with an underscore, or before a code block.
_TOOL_WITH_UNDERSCORE = re.compile(r"^[a-z][a-z0-9]*(?:_[a-z0-9]+)+" + _REPEAT + "$")
_SUMMARY = re.compile(r"^Self-improvement review:")  # agent/background_review.py summary_callback
# display.verb.* (English; the gateway's locale is English for every profile here).
VERBS = ("Searching the web", "Reading skill", "Listing skills", "Updating skill", "Searching past sessions",
         "Searching files", "Running code", "Generating image", "Generating video", "Generating speech",
         "Looking at the image", "Updating memory", "Updating tasks", "Delegating", "Scheduling", "Browsing",
         "Clicking", "Typing", "Reading", "Writing", "Editing", "Running", "Asking")
_TAGS = re.compile(r"<(\s*/?\s*)(mattermost_thread|relay_context)", re.IGNORECASE)


def _leading_symbol(line: str) -> int:
    """Length of the emoji prefix of a line (symbols, variation selectors, joiners), 0 if it starts otherwise."""
    i = 0
    while i < len(line):
        ch = line[i]
        if ch in "️︎‍" or 0x1F3FB <= ord(ch) <= 0x1F3FF:
            i += 1
            continue
        if unicodedata.category(ch) in ("So", "Sk") or 0x1F000 <= ord(ch) <= 0x1FAFF or 0x2600 <= ord(ch) <= 0x27BF:
            i += 1
            continue
        break
    return i


def _is_progress_line(line: str) -> bool:
    n = _leading_symbol(line)
    if n == 0 or not line[n:n + 1].isspace():
        return False
    rest = line[n:].strip()
    if not rest:
        return False
    if any(p.match(rest) for p in _PROGRESS) or _TOOL_WITH_UNDERSCORE.match(rest) or _SUMMARY.match(rest):
        return True
    return any(rest == verb or rest.startswith(verb + " ") for verb in VERBS)


def _is_status(post: dict) -> bool:
    """A status post by its text, or a progress post in plain words (``props.relay_progress``, progress.py), whose
    text ("✓ 14 шагов · 2 мин") reads like an answer."""
    props = post.get("props") or {}
    if isinstance(props, dict) and props.get("relay_progress"):
        return True
    return is_status_post(post.get("message") or "")


def is_status_post(text: str) -> bool:
    """A bot post that only reports progress: every line is a Hermes progress line (a terminal tool's code block
    after its header counts with it). Answers that merely start with an emoji ("✅ Готово", "👍", an emoji list) are
    not status posts."""
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    if not lines or lines[0].startswith(TRANSCRIPT_MARK):
        return False
    first = lines[0][_leading_symbol(lines[0]):].strip()
    if _leading_symbol(lines[0]) and re.match(rf"^{_TOOL}\(\[", first):
        return True  # tool_verbose: "{emoji} {tool}({keys})" and the arguments below it
    in_code = False
    for line in lines:
        if line.startswith("```"):
            in_code = not in_code
            continue
        if in_code:
            continue
        n = _leading_symbol(line)
        rest = line[n:].strip()
        # tool_head before a code block ("💻 terminal" + ```cmd```): a bare identifier is a tool name there.
        if n and re.match(rf"^{_TOOL}{_REPEAT}$", rest) and "```" in text:
            continue
        if not _is_progress_line(line):
            return False
    return True


def _clip(text: str, limit: int) -> str:
    text = " ".join(text.split())
    text = _TAGS.sub(lambda m: "‹" + m.group(1) + m.group(2), text)
    return text if len(text) <= limit else text[: limit - 1] + "…"


def transcript_of(text: str) -> str | None:
    """The quoted text of a transcript echo ``🎙️ "…"``, else None."""
    text = text.strip()
    if not text.startswith(TRANSCRIPT_MARK):
        return None
    body = text[len(TRANSCRIPT_MARK):].lstrip("️").strip()
    if len(body) >= 2 and body[0] in "\"“«" and body[-1] in "\"”»":
        body = body[1:-1]
    return body


def _files(post: dict) -> str:
    """``[file: name]`` for each attachment (names from the post's metadata), ``[file]`` when unnamed."""
    files = ((post.get("metadata") or {}).get("files")) or []
    names = [f.get("name") for f in files if isinstance(f, dict) and f.get("name")]
    if names:
        return " ".join(f"[file: {_clip(name, 80)}]" for name in names[:5])
    return "[file]" if post.get("file_ids") else ""


def _is_voice(post: dict) -> bool:
    if (post.get("props") or {}).get("relay_voice"):
        return True
    files = ((post.get("metadata") or {}).get("files")) or []
    return any(str(f.get("mime_type") or "").startswith("audio/") or f.get("extension") in ("m4a", "ogg", "mp3", "wav")
               for f in files if isinstance(f, dict))


def _normalized(text: str) -> str:
    return " ".join(text.split()).casefold()


def lines_of(posts: list[dict], person: str, bot: str, turn_text: str | None = None) -> list[str]:
    """One line per post worth telling, oldest first: the person's posts and this bot's (nobody else's).

    Person posts after the bot's last answer (the root aside) are the ones a gateway batches into this very turn:
    when ``turn_text`` is given (the turn's post is in the thread) they are left out if it holds them, or if it is
    empty (unknown), so nothing is told twice. ``None`` (a plugin-injected turn) keeps them all."""
    kept = [p for p in posts if not p.get("type") and not p.get("delete_at")
            and p.get("user_id") in (person, bot)
            and not (p.get("user_id") == person and str((p.get("props") or {}).get("from_webhook", "")).lower() == "true")]
    answers = [i for i, p in enumerate(kept) if p.get("user_id") == bot
               and transcript_of(p.get("message") or "") is None and not _is_status(p)
               and (p.get("message") or "").strip()]
    last_answer = answers[-1] if answers else -1
    turn = None if turn_text is None else _normalized(turn_text)
    out: list[str] = []
    for i, post in enumerate(kept):
        text = (post.get("message") or "").strip()
        if post.get("user_id") == bot:
            said = transcript_of(text)
            if said is not None:
                if said and not (i > last_answer and i > 0 and _in_turn(said, turn)):
                    out.append(f"person (voice message, transcribed): {_clip(said, PERSON_POST_CHARS)}")
                continue
            if not text or _is_status(post):
                continue
            out.append(f"you: {_clip(text, BOT_POST_CHARS)}")
            continue
        if i > last_answer and i > 0 and _in_turn(text, turn):
            continue  # batched into this turn
        following = kept[i + 1] if i + 1 < len(kept) else None
        echoed = (following is not None and following.get("user_id") == bot
                  and transcript_of(following.get("message") or "") is not None)
        files = "" if (echoed and _is_voice(post)) else _files(post)
        if text or files:
            out.append("person: " + " ".join(part for part in (_clip(text, PERSON_POST_CHARS), files) if part))
    return out


def _in_turn(text: str, turn: str | None) -> bool:
    """Whether the turn's own text already holds this post (an empty text is decided by its transcript)."""
    if turn is None:
        return False
    if not turn:
        return True
    probe = _normalized(text)[:60]
    return bool(probe) and probe in turn


def _budget(lines: list[str]) -> list[str]:
    """The root line plus the newest lines that fit MAX_CHARS (the oldest replies go first)."""
    if not lines:
        return lines
    kept: list[str] = []
    used = len(lines[0])
    for line in reversed(lines[1:]):
        if used + len(line) + 1 > MAX_CHARS:
            kept.append("… (earlier replies left out)")
            break
        kept.append(line)
        used += len(line) + 1
    return [lines[0], *reversed(kept)]


class _Deadline:
    def __init__(self, seconds: float):
        self.end = time.monotonic() + seconds

    def timeout(self) -> float:
        """The next request's timeout, 0 when the deadline has passed."""
        left = self.end - time.monotonic()
        return 0.0 if left < 0.2 else min(REQUEST_TIMEOUT_S, left)


def _get(request, deadline: _Deadline, base: str, token: str, path: str) -> dict | None:
    timeout = deadline.timeout()
    if not timeout:
        return None
    status, payload = request("GET", f"{base}/api/v4/{path}", token, timeout_s=timeout)
    return payload if status == 200 and isinstance(payload, dict) else None


_bot_ids: dict[str, str] = {}
_bot_lock = threading.Lock()


def bot_user_id(request, deadline: _Deadline, base: str, token: str) -> str:
    """This bot's own user id (``users/me`` with its token), cached per server and token."""
    key = hashlib.sha256(f"{base}\n{token}".encode()).hexdigest()
    with _bot_lock:
        if key in _bot_ids:
            return _bot_ids[key]
    me = _get(request, deadline, base, token, "users/me")
    uid = (me or {}).get("id") or ""
    if uid:
        with _bot_lock:
            _bot_ids[key] = uid
    return uid


def _root_transcript(request, deadline: _Deadline, base: str, token: str, root: dict, bot: str) -> dict | None:
    """The transcript echo of a top-level voice post. The gateway echoes it where the post's own session lives, the
    DM's root (no ``root_id``), so it is not in the thread: look among the next posts of the channel."""
    channel = root.get("channel_id")
    if not channel:
        return None
    payload = _get(request, deadline, base, token, f"channels/{channel}/posts?after={root['id']}&per_page=20")
    if payload is None or not isinstance(payload.get("posts"), dict):
        return None
    later = sorted((p for p in payload["posts"].values() if isinstance(p, dict)), key=lambda p: p.get("create_at") or 0)
    for post in later:
        if post.get("id") == root["id"]:
            continue  # Mattermost's ``after`` page may include the post itself
        if (post.get("user_id") == bot and not post.get("root_id") and not post.get("type")
                and transcript_of(post.get("message") or "") is not None
                and (post.get("create_at") or 0) - (root.get("create_at") or 0) <= TRANSCRIPT_WINDOW_MS):
            return post
        if post.get("user_id") == root.get("user_id") and not post.get("root_id"):
            return None  # the person posted again at the root first: an echo after that is not this post's
    return None


def thread_posts(request, deadline: _Deadline, base: str, token: str, root_id: str,
                 bot: str) -> list[dict] | None:
    """The thread's posts, oldest first (a top-level voice root followed by its transcript echo), or None when
    Mattermost did not answer."""
    payload = _get(request, deadline, base, token, f"posts/{root_id}/thread")
    if payload is None or not isinstance(payload.get("posts"), dict):
        return None
    posts = sorted((p for p in payload["posts"].values() if isinstance(p, dict)),
                   key=lambda p: (p.get("create_at") or 0, p.get("id") or ""))
    root = posts[0] if posts and posts[0].get("id") == root_id else None
    if root is not None and not (root.get("message") or "").strip() and root.get("file_ids"):
        following = posts[1] if len(posts) > 1 else None
        if following is None or transcript_of(following.get("message") or "") is None:
            echo = _root_transcript(request, deadline, base, token, root, bot)
            if echo is not None:
                posts.insert(1, echo)
    return posts


def before(posts: list[dict], message_id: str) -> list[dict]:
    """The posts before the turn's own post (by creation time); all of them when the post is not in the thread
    (a turn a plugin injected)."""
    mine = next((p for p in posts if p.get("id") == message_id), None)
    if mine is None:
        earlier = posts
    else:
        at = mine.get("create_at") or 0
        earlier = [p for p in posts if p.get("id") != message_id and (p.get("create_at") or 0) <= at]
    return earlier if len(earlier) <= MAX_POSTS else [earlier[0], *earlier[-(MAX_POSTS - 1):]]


def format_note(lines: list[str]) -> str | None:
    if not lines:
        return None
    return (f"<{TAG} source=\"the earlier posts of this Mattermost thread, which this session did not see\">\n"
            + "\n".join(_budget(lines)) +
            f"\n</{TAG}>\nThis chat continues the thread above: you (the bot) and the person already said these "
            "things there, so answer in their context and do not ask again for what they already told you.")


def enabled(setting: str) -> bool:
    return setting.strip().lower() not in ("off", "0", "false", "no", "disabled")


def note_for_turn(*, is_first_turn: bool, thread_id: str, message_id: str, person: str, chat: str, credentials,
                  request, turn_text: str = "", setting: str = "", deadline_s: float = DEADLINE_S
                  ) -> tuple[str | None, str]:
    """(note, why) for this turn: the thread's earlier posts on the first turn of a thread session, else nothing."""
    if not enabled(setting):
        return None, "off"
    if not is_first_turn:
        return None, "not-first-turn"
    if not thread_id:
        return None, "no-thread"
    if message_id and message_id == thread_id:
        return None, "root-post"  # the session starts at the thread's root: nothing came before
    if not person or not chat:
        return None, "no-person"
    base, token = credentials()
    if not base or not token:
        return None, "no-credentials"
    deadline = _Deadline(deadline_s)
    if not deadline.timeout():
        return None, "no-time"
    bot = bot_user_id(request, deadline, base, token)
    if not bot:
        return None, "no-bot-id"
    posts = thread_posts(request, deadline, base, token, thread_id, bot)
    if posts is None:
        return None, "fetch-failed"
    root = next((p for p in posts if p.get("id") == thread_id), None)
    if root is None or root.get("channel_id") != chat:
        return None, "other-channel"
    own = bool(message_id) and any(p.get("id") == message_id for p in posts)
    lines = lines_of(before(posts, message_id), person, bot, turn_text if own else None)
    note = format_note(lines)
    return note, f"thread:{len(lines)}" if note else "thread-empty"
