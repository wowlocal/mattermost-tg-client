"""Thread context: the earlier posts of a Mattermost DM thread, for the first turn of the session that thread opens
(docs/relay-agent-browser.md, "Thread context").

Hermes keys a Mattermost session by thread: a reply in a thread (``root_id`` set) goes to the session
``...:dm:<channel>:<root id>``, while a top-level DM post goes to the DM's own session ``...:dm:<channel>`` (the
adapter makes a top-level post a thread root only outside DMs). With ``MATTERMOST_REPLY_MODE=thread`` the bot still
answers a top-level DM post inside a new thread, so the person's first reply under that answer starts a brand-new
session that saw neither their root post nor the bot's answer (2026-12-03: "where should I open the order history,
on Ozon...?" right after a Profi.ru request). With flat replies the same happens when the person replies in a thread.

Until Hermes carries a thread's history itself, ``pre_llm_call`` on the first turn of a DM thread session (the session
has no history yet and the turn's post is a reply) reads the thread from Mattermost with the bot's token and returns
the posts before this one as a short fenced note. The note persists as the turn's ``api_content``, so it is told
once. Status posts of the bot (tool progress, self-improvement summaries: every line starts with a symbol) are left
out; a voice transcript echo (``🎙️ "..."``) is kept as what the person said.
"""

from __future__ import annotations

import logging
import unicodedata

logger = logging.getLogger(__name__)

# The note's budget: well under Hermes' hook-output spill threshold (hooks.output_spill.max_chars, 10000).
MAX_CHARS = 6000
POST_CHARS = 800
MAX_POSTS = 60
FETCH_TIMEOUT_S = 5
TRANSCRIPT_MARK = "\U0001F399"  # 🎙 (the gateway's transcript echo, with or without its variation selector)
TAG = "mattermost_thread"
# How long after a voice post its transcript echo may come (transcription takes seconds).
TRANSCRIPT_WINDOW_MS = 120_000


def _is_symbol(ch: str) -> bool:
    return unicodedata.category(ch) in ("So", "Sk", "Sm") or 0x1F000 <= ord(ch) <= 0x1FAFF or 0x2600 <= ord(ch) <= 0x27BF


def is_status_post(text: str) -> bool:
    """A bot post that only reports progress: every non-empty line starts with a symbol (``⚙️ tool_describe…``,
    ``📚 Reading skill…``, ``💾 Self-improvement review…``). A transcript echo is not one."""
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    if not lines or lines[0].startswith(TRANSCRIPT_MARK):
        return False
    return all(_is_symbol(line[0]) for line in lines)


def _clip(text: str, limit: int) -> str:
    text = " ".join(text.split())
    text = text.replace(f"</{TAG}", f"‹/{TAG}").replace(f"<{TAG}", f"‹{TAG}")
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


def lines_of(posts: list[dict], person: str) -> list[str]:
    """One line per post worth telling, oldest first. ``person`` is the human's user id; in a DM every other
    (non-system) post is the bot's own."""
    out: list[str] = []
    for i, post in enumerate(posts):
        if post.get("type"):  # system posts (joins, header changes)
            continue
        text = (post.get("message") or "").strip()
        mine = post.get("user_id") != person
        if mine:
            said = transcript_of(text)
            if said is not None:
                if said:
                    out.append(f"person (voice message, transcribed): {_clip(said, POST_CHARS)}")
                continue
            if not text or is_status_post(text):
                continue
            out.append(f"you: {_clip(text, POST_CHARS)}")
        else:
            if text:
                out.append(f"person: {_clip(text, POST_CHARS)}")
            elif post.get("file_ids"):
                following = posts[i + 1] if i + 1 < len(posts) else None
                echoed = (following is not None and following.get("user_id") != person
                          and transcript_of(following.get("message") or "") is not None)
                if not echoed:
                    out.append("person: [sent an attachment]")
    return out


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


def _root_transcript(base: str, token: str, root: dict, request) -> dict | None:
    """The transcript echo of a top-level voice post. The gateway echoes it where the post's own session lives, the
    DM's root (no ``root_id``), so it is not in the thread: look among the next posts of the channel."""
    channel = root.get("channel_id")
    if not channel:
        return None
    status, payload = request("GET", f"{base}/api/v4/channels/{channel}/posts?after={root['id']}&per_page=20", token,
                              timeout_s=FETCH_TIMEOUT_S)
    if status != 200 or not isinstance(payload.get("posts"), dict):
        return None
    later = sorted((p for p in payload["posts"].values() if isinstance(p, dict)), key=lambda p: p.get("create_at") or 0)
    for post in later:
        if post.get("id") == root["id"]:
            continue  # Mattermost's ``after`` page may include the post itself
        if (post.get("user_id") != root.get("user_id") and not post.get("root_id") and not post.get("type")
                and transcript_of(post.get("message") or "") is not None
                and (post.get("create_at") or 0) - (root.get("create_at") or 0) <= TRANSCRIPT_WINDOW_MS):
            return post
        if post.get("user_id") == root.get("user_id") and not post.get("root_id"):
            return None  # the person posted again at the root first: an echo after that is not this post's
    return None


def thread_posts(base: str, token: str, root_id: str, request) -> list[dict] | None:
    """The thread's posts, oldest first (a top-level voice root followed by its transcript echo), or None when
    Mattermost did not answer."""
    status, payload = request("GET", f"{base}/api/v4/posts/{root_id}/thread", token, timeout_s=FETCH_TIMEOUT_S)
    if status != 200 or not isinstance(payload.get("posts"), dict):
        return None
    posts = sorted((p for p in payload["posts"].values() if isinstance(p, dict)),
                   key=lambda p: (p.get("create_at") or 0, p.get("id") or ""))
    root = posts[0] if posts and posts[0].get("id") == root_id else None
    if root is not None and not (root.get("message") or "").strip() and root.get("file_ids"):
        following = posts[1] if len(posts) > 1 else None
        if following is None or transcript_of(following.get("message") or "") is None:
            echo = _root_transcript(base, token, root, request)
            if echo is not None:
                posts.insert(1, echo)
    return posts


def before(posts: list[dict], message_id: str) -> list[dict]:
    """The posts before the turn's own post (by creation time); all of them when the post is not in the thread
    (a turn a plugin injected)."""
    mine = next((p for p in posts if p.get("id") == message_id), None)
    if mine is None:
        return posts[-MAX_POSTS:]
    at = mine.get("create_at") or 0
    earlier = [p for p in posts if p.get("id") != message_id and (p.get("create_at") or 0) <= at]
    return earlier[-MAX_POSTS:] if len(earlier) <= MAX_POSTS else [earlier[0], *earlier[-(MAX_POSTS - 1):]]


def format_note(lines: list[str]) -> str | None:
    if not lines:
        return None
    return (f"<{TAG} source=\"the earlier posts of this Mattermost thread, which this session did not see\">\n"
            + "\n".join(_budget(lines)) +
            f"\n</{TAG}>\nThis chat continues the thread above: you (the bot) and the person already said these "
            "things there, so answer in their context and do not ask again for what they already told you.")


def note_for_turn(*, is_first_turn: bool, thread_id: str, message_id: str, person: str, credentials,
                  request) -> tuple[str | None, str]:
    """(note, why) for this turn: the thread's earlier posts on the first turn of a thread session, else nothing."""
    if not is_first_turn:
        return None, "not-first-turn"
    if not thread_id:
        return None, "no-thread"
    if message_id and message_id == thread_id:
        return None, "root-post"  # the session starts at the thread's root: nothing came before
    base, token = credentials()
    if not base or not token:
        return None, "no-credentials"
    posts = thread_posts(base, token, thread_id, request)
    if posts is None:
        return None, "fetch-failed"
    lines = lines_of(before(posts, message_id), person)
    note = format_note(lines)
    return note, f"thread:{len(lines)}" if note else "thread-empty"
