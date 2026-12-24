"""Limit the model's tool palette to capabilities of the originating Relay device.

Hermes memoizes tool definitions by profile and enabled/disabled toolsets. A
probe alone therefore leaks across turns. Restrict that selection before
both agent construction and deferred catalog assembly. Device metadata is
only for discovery. The device still authorizes each operation.
"""
from __future__ import annotations

import functools
import logging
import sys
import threading
import types

logger = logging.getLogger(__name__)
TOOLSETS = {"relay_phone": "phone"}
_STATE = "_relay_browser_device_toolsets"
_MARK = "__relay_device_toolsets__"


def available(message_id, chat_id, actor_id, now=None):
    """No inheritance from another post in the same chat or another device."""
    from . import context
    import time
    if not message_id or not chat_id or not actor_id:
        return frozenset()
    with context._lock:
        item = context._stash.get(message_id)
        if (not item or not item.get("device") or item["chat"] != chat_id
                or item.get("person") != actor_id or not 0 <= (time.time() if now is None else now) - item["at"] < context._STASH_TTL_S):
            return frozenset()
        return item.get("capabilities", frozenset())


def for_source(source):
    if (getattr(getattr(source, "platform", None), "value", None) != "mattermost"
            or getattr(source, "chat_type", "") != "dm" or getattr(source, "is_bot", False)):
        return frozenset()
    return available(getattr(source, "message_id", ""), getattr(source, "chat_id", ""), getattr(source, "user_id", ""))


def for_turn():
    from . import _session
    if _session("HERMES_SESSION_PLATFORM") != "mattermost":
        return frozenset()
    return available(_session("HERMES_SESSION_MESSAGE_ID"), _session("HERMES_SESSION_CHAT_ID"),
                     _session("HERMES_SESSION_ACTOR_ID") or _session("HERMES_SESSION_USER_ID"))


def filter_toolsets(selection, capabilities):
    enabled, disabled = selection
    # Subtract at both levels. Hermes composites can otherwise enable
    # a tool again, and a session policy can recompute the enabled list.
    remove = {k for k, feature in TOOLSETS.items() if feature not in capabilities}
    if not remove:
        return selection
    return ([x for x in enabled if x not in remove] if enabled is not None else None,
            list(dict.fromkeys([*(disabled or ()), *sorted(remove)])))


def _shared():
    state = types.ModuleType(_STATE)
    state.lock = threading.Lock()
    state.profiles = {}
    return sys.modules.setdefault(_STATE, state)


def install(mixin, profile, lookup):
    """One reversible wrapper per gateway, as with topic_sessions."""
    state = _shared()
    attr = "_resolve_turn_toolsets"
    with state.lock:
        current = mixin.__dict__.get(attr)
        if not callable(current):
            raise RuntimeError("no per-turn tool resolver")
        if getattr(current, _MARK, None) is not state:
            @functools.wraps(current)
            def resolve(runner, user_config, source, platform_key):
                chosen = current(runner, user_config, source, platform_key)
                if not state.profiles:
                    return chosen
                features = frozenset()
                if platform_key == "mattermost":
                    try:
                        from .topic_sessions import adapter_profile
                        adapter = runner._delivery_adapter_for(source)
                        owner = adapter_profile(adapter) if adapter is not None else ""
                        fn = state.profiles.get(owner)
                        if fn is not None and (not getattr(source, "profile", None) or source.profile == owner):
                            features = fn(source)
                    except Exception:
                        logger.debug("no device capability match")
                return filter_toolsets(chosen, features)

            setattr(resolve, _MARK, state)
            setattr(mixin, attr, resolve)
        state.profiles[profile] = lookup

    def uninstall():
        with state.lock:
            if state.profiles.get(profile) is lookup:
                state.profiles.pop(profile, None)
            active = mixin.__dict__.get(attr)
            if not state.profiles and getattr(active, _MARK, None) is state:
                setattr(mixin, attr, active.__wrapped__)
    return uninstall


def register(ctx):
    """An unsupported gateway gets no conditional tools."""
    hooks = []
    try:
        from gateway.run_turn import GatewayTurnMixin
        ctx.on_unload(lambda: hooks and hooks.pop()())
        profile = str(getattr(ctx, "profile_name", "") or "default")
        hooks.append(install(GatewayTurnMixin, profile, lambda source: for_source(source)))
    except Exception as exc:
        logger.info("device toolsets unavailable: %s", type(exc).__name__)
        return False
    return True
