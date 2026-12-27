"""Drop internal Relay control envelopes at the Mattermost delivery boundary.

The same gateway can host multiple bots and multiple plugin versions. Route by
adapter owner and remove the wrapper when the last owner unloads.
"""
from __future__ import annotations

import functools
import re
import sys
import threading
import types

from .topic_sessions import adapter_profile, _is_mattermost

_STATE = "_relay_mattermost_delivery_v1"
_REVIEW = re.compile(r"💾\s*Self-improvement review:\s+\S[\s\S]*")
_REDIRECT = re.compile(
    r"↪\ufe0f? (?:Redirected current run(?: \([^\n()]{1,160}\))?\. I'll adjust using your correction\."
    r"|Текущий запуск перенаправлен(?: \([^\n()]{1,160}\))?\. Скорректирую работу с учётом вашей правки\.)"
)
_SILENT = re.compile(r"\[(?!\[)[^\x60]*\[\s*SILENT\s*\][.!\s]*\]", re.IGNORECASE)


def suppress(text, metadata=None):
    if not isinstance(text, str):
        return False
    value = text.strip()
    if not value:
        return False
    if isinstance(metadata, dict) and metadata.get("_interim_send") and _REVIEW.fullmatch(value):
        return True
    if _REDIRECT.fullmatch(value.split('\n\n', 1)[0]):
        return True
    # A model sometimes surrounds an internal tap acknowledgement with a second
    # pair of brackets. A quoted example or a normal sentence mentioning it stays.
    return value.upper() == "[SILENT]" or bool(_SILENT.fullmatch(value))


def _registry():
    fresh = types.ModuleType(_STATE)
    fresh.lock = threading.Lock()
    fresh.profiles = {}
    fresh.methods = {}
    return sys.modules.setdefault(_STATE, fresh)


def attach(adapter):
    if _is_mattermost(adapter):
        attach_class(type(adapter))


def _wrap(reg, method, original, original_send):
    def skip(obj, text, metadata=None):
        gate = reg.profiles.get(adapter_profile(obj))
        return gate is not None and _is_mattermost(obj) and gate(text, metadata)

    if method == "send":
        @functools.wraps(original)
        async def send(self, chat_id, content, *args, **kwargs):
            metadata = kwargs.get("metadata", args[1] if len(args) > 1 else None)
            if skip(self, content, metadata):
                content = ""
            return await original(self, chat_id, content, *args, **kwargs)
        return send

    @functools.wraps(original)
    async def edit(self, chat_id, message_id, content, *args, **kwargs):
        if skip(self, content, kwargs.get("metadata")):
            # Use the adapter's no-op SendResult. An empty PATCH would erase a visible post.
            return await original_send(self, chat_id, "")
        return await original(self, chat_id, message_id, content, *args, **kwargs)
    return edit


def attach_class(cls):
    reg = _registry()
    with reg.lock:
        if not reg.profiles or (cls, "send") in reg.methods:
            return
        send = getattr(cls, "send", None)
        if not callable(send):
            return
        for method in ("send", "edit_message"):
            original = getattr(cls, method, None)
            if not callable(original):
                continue
            wrapper = _wrap(reg, method, original, send)
            reg.methods[cls, method] = (original, wrapper, method in cls.__dict__)
            setattr(cls, method, wrapper)


def attach_loaded(**kwargs):
    # A widget event or an overnight task can be the first event after a cold start.
    # Hermes loads a platform under different import names in different releases.
    for name, module in tuple(sys.modules.items()):
        if "mattermost" in name and module is not None:
            cls = vars(module).get("MattermostAdapter") if isinstance(module, types.ModuleType) else None
            if isinstance(cls, type):
                attach_class(cls)


def transform(response_text="", platform="", **kwargs):
    if str(getattr(platform, "value", platform)).lower() == "mattermost" and suppress(response_text):
        return "[SILENT]"
    return None


def register(ctx):
    profile = str(getattr(ctx, "profile_name", "") or "default")
    reg = _registry()

    def remove():
        with reg.lock:
            if reg.profiles.get(profile) is suppress:
                reg.profiles.pop(profile, None)
            if not reg.profiles:
                for (cls, method), (original, wrapper, own) in list(reg.methods.items()):
                    if getattr(cls, method, None) is wrapper:
                        if own:
                            setattr(cls, method, original)
                        else:
                            delattr(cls, method)
                    reg.methods.pop((cls, method), None)

    ctx.on_unload(remove)
    with reg.lock:
        reg.profiles[profile] = suppress
    attach_loaded()
    hook = getattr(ctx, "register_hook", None)
    if callable(hook):
        hook("pre_llm_call", attach_loaded)
        hook("transform_llm_output", transform)
