"""Topic sessions (docs/relay-bot-topics.md, "Sessions"): in a bot DM shown as topics, each topic is one session from
its first post, so topics run side by side and only a post in the same topic can redirect that topic's run.

The cause (Hermes 3e33ec2a9d). ``MattermostAdapter._handle_ws_event`` makes a top-level post its own thread root in
reply mode ``thread`` *outside DMs only* (``... and not is_dm and post_id``), so a top-level DM post, which is a new
topic in Relay, arrives with ``thread_id=None``. ``BasePlatformAdapter.handle_message`` keys it with
``build_session_key`` to the DM's own session ``agent:<ns>:mattermost:dm:<channel>``, which every topic's first post
shares. When that session is still running another topic's first turn, the post goes to the busy path
(``busy_input_mode: interrupt``: "↪ Redirected current run ... I'll adjust using your correction") and is folded into
the other topic's run. The answer then lands in whichever topic that run belongs to. Replies inside a topic
(``root_id`` set) were always keyed to the thread, so only the topics' first posts collided.

The fix. No plugin hook runs before that key: ``pre_gateway_dispatch`` fires in the runner, after the adapter has
already sent the post down the busy path. So while this plugin is loaded, :func:`register` wraps
``BasePlatformAdapter.handle_message``, the entry every adapter's inbound message takes, for the Mattermost adapter of
*this* profile only. In reply mode ``thread``, a person's top-level DM post gets ``thread_id`` = its own post id before
anything derives a key from it. A top-level slash command is left as it was (keyed to the DM): a top-level ``/stop``
still stops every run in the chat, ``/new`` and its ``/approve`` confirmation still meet in one session, and Relay
does not count a top-level command post as a topic either (``BotTopics.isTopicRoot``). Who uses Relay follows
``RELAY_BROWSER_RELAY_CLIENTS`` (relay_client.py): ``all`` (default) every DM, ``auto`` the people known to use
Relay and posts that carry Relay's own props, ``off`` none. This is the adapter's own rule for channel posts, and the same rewrite core's Telegram
topic recovery does (``_apply_topic_recovery``: ``event.source = replace_source(source, thread_id=...)``). Every later
key (the adapter's busy guard, the runner's session, the store's route) then names the topic. Replies, progress and
status posts carry that ``thread_id`` as ``root_id``, so they stay in the topic, as they did before. A later reply in
the topic has ``root_id`` = the same post, so it reaches the same session; ``thread_context.py`` sees the root post
as the session's first turn and adds nothing.

Several profiles share one gateway process (``multiplex_profiles``), each with its own copy of this plugin, possibly
of different versions. One wrapper serves them all through a registry kept outside any copy's module
(``sys.modules[_STATE]``): each copy adds an entry on load and removes it on unload, and the entry (that copy's own
code) decides whether a post is its profile's and what to do with it. The wrapper, whichever copy installed it, only
calls the entries, so its code and the registry's layout (``lock``, ``rewrites``, ``original``, ``wrapper``) must
never change; a change needs a new ``_STATE`` name. When no entry is left, the original method is restored if nothing
else has wrapped it since. The wrapper never raises into the gateway: a failed entry leaves the post as the adapter
built it.

It goes live when the plugin loads (``hermes plugins enable``) and needs no gateway restart. A Hermes that keys DM
top-level posts itself (upstream/mattermost-dm-thread-sessions.patch) sends posts that already have a thread, and
then this does nothing. ``RELAY_BROWSER_TOPIC_SESSIONS=off`` (process environment or the profile's .env, read when
the plugin loads) turns it off.
"""

from __future__ import annotations

import functools
import logging
import sys
import threading
import types
from typing import Any, Callable

logger = logging.getLogger(__name__)

SWITCH = "RELAY_BROWSER_TOPIC_SESSIONS"
# The shared registry's home: a plain module in sys.modules, so every copy of the plugin (one per profile, each
# imported under its own name) finds the same one. Its layout is frozen (see the module docstring).
_STATE = "_relay_browser_topic_sessions_state"
# Marks the wrapper (its value: the registry module).
_MARK = "__relay_topic_sessions__"


def enabled(setting: str) -> bool:
    return (setting or "").strip().lower() not in ("off", "0", "false", "no", "disabled")


def _state() -> types.ModuleType:
    state = sys.modules.get(_STATE)
    if state is None:
        fresh = types.ModuleType(_STATE, "relay_browser topic sessions: the wrapper's registry, shared by profiles")
        fresh.lock = threading.Lock()
        fresh.rewrites = {}  # profile name -> entry(adapter, event), called for every inbound message
        fresh.original = None  # BasePlatformAdapter.handle_message before the wrapper
        fresh.wrapper = None
        state = sys.modules.setdefault(_STATE, fresh)  # atomic: two copies loading at once agree on one
    return state


def adapter_profile(adapter: Any) -> str:
    """The profile an adapter serves: its owner (a multiplexed secondary bot), else the gateway's primary profile
    (``default`` on a multiplexing host, the launching profile otherwise)."""
    owner = getattr(adapter, "_owner_profile", None)
    if isinstance(owner, str) and owner.strip():
        return owner.strip()
    primary = getattr(getattr(adapter, "gateway_runner", None), "_primary_profile_name", None)
    if not (isinstance(primary, str) and primary.strip()):
        try:
            from gateway.run import _gateway_runner_ref  # type: ignore
            primary = getattr(_gateway_runner_ref(), "_primary_profile_name", None)
        except Exception:
            primary = None
    return primary.strip() if isinstance(primary, str) and primary.strip() else "default"


def _is_mattermost(adapter: Any) -> bool:
    platform = getattr(adapter, "platform", None)
    return str(getattr(platform, "value", platform) or "").lower() == "mattermost"


def _is_command(event: Any) -> bool:
    get_command = getattr(event, "get_command", None)
    if callable(get_command):
        try:
            return bool(get_command())
        except Exception:
            pass
    return str(getattr(event, "text", "") or "").lstrip().startswith("/")


def _has_relay_props(post: dict) -> bool:
    props = post.get("props") or {}
    return isinstance(props, dict) and any(str(key).startswith("relay_") for key in props)


def topic_root(adapter: Any, event: Any, uses_relay: Callable[[str], bool] | None = None) -> str:
    """The post id a Mattermost DM post should be keyed by as a topic's root, or "" to leave the post as it is.

    Only a person's top-level post in a DM, received from Mattermost (``raw_message`` is the post, no ``root_id``),
    to an adapter that answers in threads, and not a slash command. A post that already has a thread, an event a
    plugin or the gateway built (no raw post, or a routed ``gateway_session_key``), a command and a flat bot are left
    alone; so is a person ``uses_relay`` says is not on Relay (unless the post carries Relay's own props)."""
    if not _is_mattermost(adapter) or str(getattr(adapter, "_reply_mode", "") or "").lower() != "thread":
        return ""
    source = getattr(event, "source", None)
    if source is None or getattr(source, "chat_type", None) != "dm" or getattr(source, "thread_id", None):
        return ""
    metadata = getattr(event, "metadata", None)
    if isinstance(metadata, dict) and metadata.get("gateway_session_key"):
        return ""
    post = getattr(event, "raw_message", None)
    if not isinstance(post, dict) or post.get("root_id") or post.get("type"):
        return ""
    post_id = str(post.get("id") or "")
    message_id = str(getattr(event, "message_id", None) or getattr(source, "message_id", None) or "")
    if not post_id or post_id != message_id or post.get("channel_id") != getattr(source, "chat_id", None):
        return ""
    if _is_command(event):
        return ""
    if uses_relay is not None and not _has_relay_props(post) and not uses_relay(str(post.get("user_id") or "")):
        return ""
    return post_id


def rewrite(adapter: Any, event: Any, uses_relay: Callable[[str], bool] | None = None) -> bool:
    """Key a topic's first post to its own thread (``event.source.thread_id`` = the post); True when it did."""
    root = topic_root(adapter, event, uses_relay)
    if not root:
        return False
    source = event.source
    try:
        from gateway.session_identity import replace_source  # type: ignore  # keeps the pinned identity
        event.source = replace_source(source, thread_id=root)
    except ImportError:
        import dataclasses
        event.source = dataclasses.replace(source, thread_id=root)
    logger.info("relay_browser: topic session for top-level DM post %s (chat %s)", root, getattr(source, "chat_id", ""))
    return True


def entry_for(profile: str, uses_relay: Callable[[str], bool] | None = None) -> Callable[[Any, Any], bool]:
    """This copy's registry entry for ``profile``: it acts only on that profile's Mattermost adapter."""
    def entry(adapter: Any, event: Any) -> bool:
        if not _is_mattermost(adapter) or adapter_profile(adapter) != profile:
            return False
        from . import chat_delivery
        chat_delivery.attach(adapter)
        return rewrite(adapter, event, uses_relay)
    return entry


def _make_wrapper(state: types.ModuleType, original: Callable) -> Callable:
    # Frozen: whichever copy installs it serves every copy's entries (see the module docstring).
    async def handle_message(self, event, *args, **kwargs):
        for entry in tuple(state.rewrites.values()):
            try:
                entry(self, event)
            except Exception:
                logging.getLogger(__name__).warning(
                    "relay_browser: topic session rewrite failed; the post keeps the adapter's key", exc_info=True)
        return await original(self, event, *args, **kwargs)

    functools.update_wrapper(handle_message, original)
    setattr(handle_message, _MARK, state)
    return handle_message


def install(profile: str, entry: Callable[[Any, Any], bool] | None = None) -> Callable[[], None] | None:
    """Serve ``profile``'s Mattermost DMs with ``entry`` (default: :func:`entry_for`); returns the uninstaller, None
    when Hermes has no ``BasePlatformAdapter.handle_message`` to wrap."""
    try:
        from gateway.platforms.base import BasePlatformAdapter  # type: ignore
    except Exception as e:
        logger.info("relay_browser: topic sessions unavailable outside a Hermes gateway (%s)", e)
        return None
    entry = entry or entry_for(profile)
    state = _state()
    with state.lock:
        current = BasePlatformAdapter.__dict__.get("handle_message")
        if current is None or not callable(current):
            logger.warning("relay_browser: topic sessions unavailable: Hermes has no BasePlatformAdapter.handle_message")
            return None
        if getattr(current, _MARK, None) is not state:
            state.original = current
            state.wrapper = _make_wrapper(state, current)
            BasePlatformAdapter.handle_message = state.wrapper
        state.rewrites[profile] = entry
    logger.info("relay_browser: topic sessions on for profile %s (a top-level Mattermost DM post is its own session)",
                profile)

    def uninstall() -> None:
        with state.lock:
            if state.rewrites.get(profile) is entry:
                del state.rewrites[profile]
            if state.rewrites:
                return
            # Restore only our own wrapper: something that wrapped it since keeps working (the empty registry makes
            # ours a pass-through).
            if BasePlatformAdapter.__dict__.get("handle_message") is state.wrapper and state.original is not None:
                BasePlatformAdapter.handle_message = state.original
                state.original = state.wrapper = None

    return uninstall


def _relay_filter() -> tuple[bool, Callable[[str], bool] | None]:
    """(on, uses_relay) from ``RELAY_BROWSER_RELAY_CLIENTS``, read now, in the profile's scope: the wrapper runs in
    the adapter's context, where another profile's settings may be active."""
    from . import relay_client
    mode = relay_client.mode()
    if mode == "off":
        return False, None
    if mode == "all":
        return True, None
    relay_client._load()  # binds this profile's relay_people.json while its scope is active

    def uses_relay(person: str) -> bool:
        return bool(person) and relay_client._known_person(person)
    return True, uses_relay


def register(ctx) -> None:
    from . import _override
    if not enabled(_override(SWITCH)):
        logger.info("relay_browser: topic sessions off (%s)", SWITCH)
        return
    on, uses_relay = _relay_filter()
    if not on:
        logger.info("relay_browser: topic sessions off (RELAY_BROWSER_RELAY_CLIENTS=off)")
        return
    try:
        profile = str(getattr(ctx, "profile_name", "") or "default")
    except Exception:
        profile = "default"
    installed: list[Callable[[], None]] = []
    # The unload first: a plugin whose unload can't be registered must not leave a wrapper behind.
    try:
        ctx.on_unload(lambda: installed and installed.pop()())
    except Exception as e:
        logger.warning("relay_browser: topic sessions not installed (no unload hook: %s)", e)
        return
    uninstall = install(profile, entry_for(profile, uses_relay))
    if uninstall is not None:
        installed.append(uninstall)
