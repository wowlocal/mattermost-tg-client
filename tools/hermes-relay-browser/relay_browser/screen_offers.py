"""Offers to put something on the person's screen (the ``screen_offer`` template, docs/relay-inline-widgets.md,
"GenUI integration"): the owner's rule is «своевременно предлагать добавить виджеты на экран, если это реально полезно»,
never silently, at most once per topic, and a «не надо» is remembered.

Kept per profile in ``relay_browser/screen_offers.json`` (at most 2000 entries, oldest dropped):

- ``topics``: topic (the Hermes session key, one per Relay topic) → when an offer was posted there and its subject;
  a second offer in the same topic is refused;
- ``answers``: person → subject → {answer: added | declined, at}; a declined subject is not offered again for
  ``DECLINE_DAYS``, an added one not while it is on the screen (the agent removes the tile; a new offer after
  ``ADDED_DAYS`` is allowed).

``check`` runs before the tool posts an offer; ``record_offer`` after; ``record_answer`` when the person taps «Не
надо» (widget_templates.answer_tap, no model) or «Добавить на экран», or when the agent closes an offer they declined
in words. Everything fails open: a broken file never stops a reply, it only stops remembering.
"""

from __future__ import annotations

import json
import logging
import re
import threading
import time
from pathlib import Path

logger = logging.getLogger(__name__)

DECLINE_DAYS = 30
ADDED_DAYS = 30
MAX_ENTRIES = 2000
_lock = threading.Lock()


def _file() -> Path | None:
    from . import _profile_home
    home = _profile_home()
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


def norm_subject(subject: str) -> str:
    return re.sub(r"[^a-z0-9а-яё]+", "-", str(subject or "").lower()).strip("-")[:40]


def _where() -> tuple[str, str]:
    """(person, topic) of the current turn: the Mattermost person and the session key (one per topic)."""
    from . import _session, _target
    person, _, _ = _target()
    topic = _session("HERMES_SESSION_KEY") or (_session("HERMES_SESSION_CHAT_ID") + ":" +
                                               _session("HERMES_SESSION_THREAD_ID"))
    return person, topic


def check(subject: str) -> dict | None:
    """None when an offer may be posted now, else a refusal for the tool's result."""
    try:
        person, topic = _where()
        key = norm_subject(subject)
        with _lock:
            state = _load()
        seen = state["topics"].get(topic) if topic else None
        if seen:
            return {"ok": False, "error": "already_offered",
                    "detail": f"You already offered to put something on the screen in this topic ({seen.get('subject')}). "
                              "One offer per topic: answer in text and do not offer again here."}
        answer = (state["answers"].get(person) or {}).get(key) if person else None
        if answer:
            age_days = (time.time() - float(answer.get("at") or 0)) / 86400
            if answer.get("answer") == "declined" and age_days < DECLINE_DAYS:
                return {"ok": False, "error": "declined_before",
                        "detail": f"They said «не надо» to {key!r} {int(age_days)} day(s) ago: do not offer it again "
                                  "and do not mention it."}
            if answer.get("answer") == "added" and age_days < ADDED_DAYS:
                return {"ok": False, "error": "already_on_screen",
                        "detail": f"{key!r} is already on their screen (added {int(age_days)} day(s) ago): update that "
                                  "tile or widget instead of offering it again."}
        return None
    except Exception as e:  # never stop a reply over the memory
        logger.info("relay_browser: screen offer check failed: %s", e)
        return None


def record_offer(subject: str, post_id: str = "") -> None:
    try:
        person, topic = _where()
        if not topic:
            return
        with _lock:
            state = _load()
            state["topics"][topic] = {"at": time.time(), "subject": norm_subject(subject), "post": post_id,
                                      "person": person}
            _save(state)
    except Exception as e:
        logger.info("relay_browser: screen offer not recorded: %s", e)


def record_answer(subject: str, person: str, answer: str) -> None:
    """answer: added | declined."""
    try:
        if not person or answer not in ("added", "declined"):
            return
        with _lock:
            state = _load()
            state["answers"].setdefault(person, {})[norm_subject(subject)] = {"answer": answer, "at": time.time()}
            _save(state)
    except Exception as e:
        logger.info("relay_browser: screen offer answer not recorded: %s", e)


def answers_of(person: str) -> dict:
    with _lock:
        return dict(_load()["answers"].get(person) or {})
