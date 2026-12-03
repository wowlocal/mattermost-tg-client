"""Tests for mattermost-dm-thread-sessions.patch: the adapter is loaded from MM_ADAPTER (default: the checkout's
plugins/platforms/mattermost/adapter.py), so the same file runs against a patched copy without editing Hermes.
Run from the Hermes checkout: venv/bin/python -m pytest -q <this file>  (or any runner that calls the test_ functions).
Unpatched HEAD 3e33ec2a9d: the first two tests fail, the other three pass."""
import asyncio, importlib.util, json, os, sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

spec = importlib.util.spec_from_file_location("patched_mm_adapter", Path(os.environ.get("MM_ADAPTER", "plugins/platforms/mattermost/adapter.py")))
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
from gateway.config import PlatformConfig

ROOT, REPLY, BOT, ALICE, DM = "root" * 6 + "aa", "repl" * 6 + "aa", "bot_user_id", "alice_user", "dm_chan"


def adapter(reply_mode="thread"):
    a = mod.MattermostAdapter(PlatformConfig(enabled=True, token="t", extra={"url": "https://mm.example.com"}))
    a._reply_mode, a._bot_user_id, a._bot_username = reply_mode, BOT, "hermes-bot"
    a.handle_message = AsyncMock()
    a._is_sender_authorized = lambda *a_, **k: True
    return a


def ws(post, channel_type="D"):
    return {"event": "posted", "data": {"post": json.dumps(post), "channel_type": channel_type, "sender_name": "@alice"}}


def thread_payload():
    posts = [{"id": ROOT, "user_id": ALICE, "message": "find me a handyman on Profi for my door handle", "create_at": 1},
             {"id": "ans", "user_id": BOT, "message": "On Profi.ru it costs from 1890 RUB.", "create_at": 2, "root_id": ROOT},
             {"id": REPLY, "user_id": ALICE, "message": "log me in and copy my old order", "create_at": 3, "root_id": ROOT}]
    return {"order": [p["id"] for p in posts], "posts": {p["id"]: p for p in posts}}


class Store:
    def __init__(self, keys=()):
        self._entries = {k: SimpleNamespace(suspended=False) for k in keys}
    def _ensure_loaded(self): pass


def run(a, post, channel_type="D"):
    asyncio.run(a._handle_ws_event(ws(post, channel_type)))
    return a.handle_message.call_args[0][0]


def test_dm_top_level_post_is_its_own_thread_root_in_thread_mode():
    ev = run(adapter(), {"id": ROOT, "user_id": ALICE, "channel_id": DM, "message": "hi", "root_id": ""})
    assert ev.source.thread_id == ROOT


def test_flat_mode_dm_top_level_post_keeps_dm_session():
    ev = run(adapter("off"), {"id": ROOT, "user_id": ALICE, "channel_id": DM, "message": "hi", "root_id": ""})
    assert ev.source.thread_id is None


def test_first_reply_in_thread_gets_thread_context():
    a = adapter("off"); a.set_session_store(Store()); a._api_get = AsyncMock(return_value=thread_payload())
    ev = run(a, {"id": REPLY, "user_id": ALICE, "channel_id": DM, "message": "log me in and copy my old order", "root_id": ROOT})
    a._api_get.assert_awaited_once_with(f"posts/{ROOT}/thread")
    assert "find me a handyman on Profi" in ev.channel_context
    assert "[assistant] On Profi.ru" in ev.channel_context
    assert "copy my old order" not in ev.channel_context  # the trigger is the turn itself


def test_reply_in_thread_with_a_session_fetches_nothing():
    a = adapter("off"); a._api_get = AsyncMock(return_value=thread_payload())
    a.set_session_store(Store())
    probe = run(a, {"id": REPLY, "user_id": ALICE, "channel_id": DM, "message": "x", "root_id": ROOT})
    key = a._source_session_key(probe.source)
    a2 = adapter("off"); a2._api_get = AsyncMock(return_value=thread_payload()); a2.set_session_store(Store([key]))
    ev = run(a2, {"id": REPLY, "user_id": ALICE, "channel_id": DM, "message": "x", "root_id": ROOT})
    a2._api_get.assert_not_awaited()
    assert ev.channel_context is None


def test_no_store_no_fetch():
    a = adapter("off"); a._api_get = AsyncMock(return_value=thread_payload())
    ev = run(a, {"id": REPLY, "user_id": ALICE, "channel_id": DM, "message": "x", "root_id": ROOT})
    a._api_get.assert_not_awaited(); assert ev.channel_context is None
