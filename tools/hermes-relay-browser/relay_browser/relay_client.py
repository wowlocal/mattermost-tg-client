"""The Relay platform hint (docs/relay-inline-widgets.md, "Discovery" and "GenUI integration"): on every turn of a
person who uses Relay, ``pre_llm_call`` adds the GenUI guide (genui_hints.guide(): turn type → card, the key rules of
genui-principles, how to call ``relay_widget_template`` without discovering it first, the screen offer; Relay does
not render markdown tables) and the browser tools' arguments. The card tools are deferred in Hermes, so without it a
first chat answer never sees them.

Who uses Relay (``RELAY_BROWSER_RELAY_CLIENTS``, from the environment or the profile's ``.env``):

- ``all`` (default): every Mattermost person this bot talks to uses Relay. The relay_browser plugin serves Relay
  bots, and Mattermost does not tell a bot which client a person uses, so this is the setting that reaches them.
- ``auto``: for a server where people also use other clients. A person counts as a Relay user once there is
  evidence, kept per profile in ``relay_browser/relay_people.json`` (at most 1000 people): a post of theirs carried
  a ``relay_*`` prop (Relay's own props: browsing context, round videos, calls; seen by ``pre_gateway_dispatch``),
  or the plugin lists one of their Relay devices (``GET /v1/layout?user_id=``; the server lists devices only to a
  bot that has an app for the person). The lookup runs in the background, one per person at a time, so a turn never
  waits on it: the hint starts with the turn after the evidence; a lookup without a device is not repeated for 6 h.
- ``off``: never.

Never in a subagent or a fork (``parent_session_id``: the background review, delegated tasks), whose replies go to
another agent, and never on a platform other than Mattermost (the CLI counts only with the dev overrides
``RELAY_BROWSER_USER_ID`` / ``RELAY_BROWSER_CHANNEL_ID``, which aim the tools at a Relay chat).
"""

from __future__ import annotations

import json
import logging
import threading
import time
import urllib.parse
from pathlib import Path

logger = logging.getLogger(__name__)

SETTING = "RELAY_BROWSER_RELAY_CLIENTS"
MODES = ("all", "auto", "off")

RELAY_HINT = "This person uses Relay (their Mattermost client, which draws chat cards natively)."

LOOKUP_TIMEOUT_S = 1.5
NEGATIVE_TTL_S = 6 * 3600
MAX_PEOPLE = 1000
POSITIVE_TTL_S = 30 * 24 * 3600
_lock = threading.Lock()
_known: dict[str, dict] | None = None  # person id -> {"at": seconds, "via": "props" | "device"}
_misses: dict[str, float] = {}  # person id -> when the device lookup found nothing
_pending: set[str] = set()  # person ids with a device lookup running
_file: Path | None = None


def _home_file() -> Path | None:
    from . import _profile_home
    home = _profile_home()
    return home / "relay_browser" / "relay_people.json" if home is not None else None


def _load() -> dict[str, dict]:
    global _known, _file
    if _known is None:
        _file = _home_file()
        _known = {}
        try:
            if _file is not None and _file.exists():
                raw = json.loads(_file.read_text())
                if isinstance(raw, dict):
                    _known = {k: v for k, v in raw.items() if isinstance(v, dict)}
        except Exception as e:
            logger.info("relay_browser: relay_people.json unreadable: %s", e)
    return _known


def mark(person: str, via: str) -> None:
    """Remember that ``person`` uses Relay."""
    if not person:
        return
    with _lock:
        known = _load()
        entry = known.get(person)
        if entry and entry.get("via") == via and time.time() - float(entry.get("at") or 0) < 3600:
            return
        known[person] = {"at": time.time(), "via": via}
        _misses.pop(person, None)
        if len(known) > MAX_PEOPLE:
            for stale in sorted(known, key=lambda k: float(known[k].get("at") or 0))[:len(known) - MAX_PEOPLE]:
                known.pop(stale, None)
        try:
            if _file is not None:
                _file.parent.mkdir(parents=True, exist_ok=True)
                tmp = _file.with_suffix(".tmp")
                tmp.write_text(json.dumps(known))
                tmp.replace(_file)
        except Exception as e:
            logger.info("relay_browser: relay_people.json not written: %s", e)


def _known_person(person: str) -> bool:
    with _lock:
        entry = _load().get(person)
    return bool(entry) and time.time() - float(entry.get("at") or 0) < POSITIVE_TTL_S


def _lookup(person: str) -> None:
    """Asks the plugin for ``person``'s Relay devices (on its own thread); remembers a device, or the miss."""
    try:
        from . import PLUGIN_ROOT, _credentials, _request
        base, token = _credentials()
        found = False
        if base and token:
            query = urllib.parse.urlencode({"user_id": person})
            status, body = _request("GET", f"{base}{PLUGIN_ROOT}/v1/layout?{query}", token, None,
                                    timeout_s=LOOKUP_TIMEOUT_S)
            found = bool(status == 200 and isinstance(body, dict) and body.get("devices"))
        if found:
            mark(person, "device")
        else:
            with _lock:
                _misses[person] = time.time()
    except Exception as e:
        logger.info("relay_browser: Relay device lookup failed: %s", e)
        with _lock:
            _misses[person] = time.time()
    finally:
        with _lock:
            _pending.discard(person)


def _start_lookup(person: str) -> None:
    """A background device lookup for ``person``, unless one runs or one missed in the last 6 h."""
    with _lock:
        missed = _misses.get(person)
        if person in _pending or (missed is not None and time.time() - missed < NEGATIVE_TTL_S):
            return
        _pending.add(person)
    threading.Thread(target=_lookup, args=(person,), name="relay-client-lookup", daemon=True).start()


def mode() -> str:
    from . import _override
    value = (_override(SETTING) or "all").strip().lower()
    return value if value in MODES else "all"


def uses_relay(person: str) -> bool:
    """Whether ``person`` (a Mattermost user id) uses Relay, as far as this bot can tell."""
    current = mode()
    if current == "off" or not person:
        return False
    if current == "all":
        return True
    if _known_person(person):
        return True
    _start_lookup(person)
    return False


def _person_of_turn(platform: str) -> str:
    """The person of a turn that may get the hint, or "" (not Mattermost, a subagent, no Relay target)."""
    from . import _override, _session
    where = platform or _session("HERMES_SESSION_PLATFORM")
    if where == "mattermost":
        return _session("HERMES_SESSION_ACTOR_ID") or _session("HERMES_SESSION_USER_ID")
    if where in ("", "cli") and _override("RELAY_BROWSER_CHANNEL_ID"):
        return _override("RELAY_BROWSER_USER_ID")
    return ""


def hint() -> str:
    """The turn's line: the Relay hint and the browser tools' arguments (docs/relay-browser-speed.md: with them in
    view the model calls a browser tool without a tool_describe round trip first)."""
    from . import browser_call_line, genui_hints
    return (RELAY_HINT + "\n" + genui_hints.guide() +
            "\nFor interactive answers, follow the requested format. Use relay_widget_template(name='accordion', "
            "data={sections:[{title,detail}]}) for expandable text. Use relay_widget_post for custom self-contained "
            "HTML and QuickJS behavior. Store viewer state in localStorage. Markdown may accompany the widget. "
            "No network or guaranteed background execution in a chat widget.\n" + browser_call_line())


def on_llm_call(platform: str = "", parent_session_id=None, sender_id: str = "", **_kw):
    """``pre_llm_call``: the Relay line, on every turn of a person who uses Relay."""
    try:
        if platform == "subagent" or parent_session_id:
            return None
        person = _person_of_turn(platform)
        if not person or not uses_relay(person):
            return None
        return {"context": hint()}
    except Exception as e:  # a hint must never stop a turn
        logger.warning("relay_browser: relay hint failed: %s", e)
        return None


def on_dispatch(event=None, **_kw):
    """``pre_gateway_dispatch``: a person's post with one of Relay's own props marks them as a Relay user."""
    try:
        source = getattr(event, "source", None)
        if getattr(getattr(source, "platform", None), "value", "") != "mattermost" or getattr(source, "is_bot", False):
            return None
        post = getattr(event, "raw_message", None)
        if not isinstance(post, dict):
            return None
        props = post.get("props") or {}
        if isinstance(props, dict) and any(str(k).startswith("relay_") for k in props):
            mark(str(post.get("user_id") or ""), "props")
    except Exception as e:
        logger.warning("relay_browser: relay client dispatch failed: %s", e)
    return None


def register(ctx) -> None:
    ctx.register_hook("pre_gateway_dispatch", on_dispatch)
    ctx.register_hook("pre_llm_call", on_llm_call)
