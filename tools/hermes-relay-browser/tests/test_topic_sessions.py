"""Tests of topic sessions (relay_browser/topic_sessions.py): a topic's first post keys its own session.

Run from tools/hermes-relay-browser:
    python3 -m unittest tests.test_topic_sessions -v
The fake-adapter tests need no Hermes. ``RealHermesTests`` drive the real ``BasePlatformAdapter.handle_message`` and
the real ``MattermostAdapter`` as committed in the Hermes checkout (``HERMES_AGENT_DIR``, default
~/.hermes/hermes-agent, adapter read from its ``HEAD`` so an uncommitted local edit can't hide the bug); they run with
Hermes' own runtime (its bootstrap re-executes a plain venv interpreter into it) and are skipped elsewhere:
    ~/.hermes/hermes-agent/.hermes/bin/hermes --run-module unittest discover -v -s tests -p test_topic_sessions.py
"""

from __future__ import annotations

import asyncio
import dataclasses
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import topic_sessions  # noqa: E402

TOPIC_A = "a" * 26
TOPIC_B = "b" * 26
REPLY = "r" * 26
CHAT = "c" * 26
PERSON = "p" * 26


# --- fakes ------------------------------------------------------------------------------------------------------

@dataclasses.dataclass
class Source:
    chat_id: str = CHAT
    chat_type: str = "dm"
    thread_id: str | None = None
    message_id: str | None = None


@dataclasses.dataclass
class Event:
    source: Source
    raw_message: dict | None = None
    message_id: str | None = None
    metadata: dict = dataclasses.field(default_factory=dict)
    text: str = "hi"


def post_event(post_id: str, root: str = "", *, chat_type: str = "dm", thread_id: str | None = None,
               text: str = "hi", props: dict | None = None) -> Event:
    post = {"id": post_id, "channel_id": CHAT, "user_id": PERSON, "message": text, "root_id": root,
            "props": props or {}}
    return Event(Source(chat_type=chat_type, thread_id=thread_id or (root or None), message_id=post_id), post, post_id,
                 text=text)


def fake_adapter(reply_mode: str = "thread", owner: str | None = None, platform: str = "mattermost"):
    return SimpleNamespace(platform=SimpleNamespace(value=platform), _reply_mode=reply_mode, _owner_profile=owner)


def fake_base_module():
    """A ``gateway.platforms.base`` whose ``BasePlatformAdapter.handle_message`` records the key its event had."""
    seen: list[tuple[str, str | None]] = []

    class BasePlatformAdapter:
        def __init__(self, reply_mode="thread", owner=None, platform="mattermost"):
            self.platform = SimpleNamespace(value=platform)
            self._reply_mode, self._owner_profile = reply_mode, owner

        async def handle_message(self, event):
            seen.append((self._owner_profile or "default", event.source.thread_id))

    base = types.ModuleType("gateway.platforms.base")
    base.BasePlatformAdapter = BasePlatformAdapter
    gateway = types.ModuleType("gateway")
    platforms = types.ModuleType("gateway.platforms")
    gateway.platforms, platforms.base = platforms, base
    modules = {"gateway": gateway, "gateway.platforms": platforms, "gateway.platforms.base": base}
    return modules, BasePlatformAdapter, seen


class FreshState(unittest.TestCase):
    def setUp(self):
        sys.modules.pop(topic_sessions._STATE, None)
        self.addCleanup(sys.modules.pop, topic_sessions._STATE, None)


# --- which posts are a topic's first post -----------------------------------------------------------------------

class TopicRootTests(unittest.TestCase):
    def test_top_level_dm_post_in_thread_mode_is_a_topic_root(self):
        self.assertEqual(topic_sessions.topic_root(fake_adapter(), post_event(TOPIC_A)), TOPIC_A)

    def test_left_alone(self):
        cases = {
            "reply in a topic": (fake_adapter(), post_event(REPLY, root=TOPIC_A)),
            "flat bot": (fake_adapter("off"), post_event(TOPIC_A)),
            "unset reply mode": (fake_adapter(""), post_event(TOPIC_A)),
            "channel post": (fake_adapter(), post_event(TOPIC_A, chat_type="channel")),
            "group post": (fake_adapter(), post_event(TOPIC_A, chat_type="group")),
            "already threaded": (fake_adapter(), post_event(TOPIC_A, thread_id=TOPIC_A)),
            "another platform": (fake_adapter(platform="telegram"), post_event(TOPIC_A)),
            "top-level /stop": (fake_adapter(), post_event(TOPIC_A, text="/stop")),
            "top-level /new": (fake_adapter(), post_event(TOPIC_A, text="  /new")),
        }
        for name, (adapter, event) in cases.items():
            with self.subTest(name):
                self.assertEqual(topic_sessions.topic_root(adapter, event), "")

    def test_events_not_from_mattermost_are_left_alone(self):
        injected = post_event(TOPIC_A)
        injected.raw_message = None  # a plugin's or the gateway's own event
        routed = post_event(TOPIC_A)
        routed.metadata = {"gateway_session_key": "agent:main:mattermost:dm:" + CHAT}
        mismatched = post_event(TOPIC_A)
        mismatched.message_id = mismatched.source.message_id = TOPIC_B
        system = post_event(TOPIC_A)
        system.raw_message["type"] = "system_join_channel"
        other_chat = post_event(TOPIC_A)
        other_chat.raw_message["channel_id"] = "x" * 26
        for name, event in {"injected": injected, "routed": routed, "mismatched": mismatched, "system": system,
                            "other chat": other_chat}.items():
            with self.subTest(name):
                self.assertEqual(topic_sessions.topic_root(fake_adapter(), event), "")

    def test_rewrite_sets_the_thread_and_keeps_the_rest(self):
        event = post_event(TOPIC_A)
        original = event.source
        self.assertTrue(topic_sessions.rewrite(fake_adapter(), event))
        self.assertEqual(event.source.thread_id, TOPIC_A)
        self.assertEqual((event.source.chat_id, event.source.message_id), (CHAT, TOPIC_A))
        self.assertIsNone(original.thread_id)  # a new source, as core's topic recovery makes it
        self.assertFalse(topic_sessions.rewrite(fake_adapter(), event))  # once threaded, nothing more to do

    def test_command_from_get_command(self):
        event = post_event(TOPIC_A, text="!approve")
        event.get_command = lambda: "approve"  # Hermes' parse, whatever the typed prefix
        self.assertEqual(topic_sessions.topic_root(fake_adapter(), event), "")

    def test_relay_people_only_in_auto_mode(self):
        nobody = lambda person: False  # noqa: E731
        self.assertEqual(topic_sessions.topic_root(fake_adapter(), post_event(TOPIC_A), nobody), "")
        self.assertEqual(topic_sessions.topic_root(fake_adapter(), post_event(TOPIC_A), lambda p: p == PERSON), TOPIC_A)
        relay_post = post_event(TOPIC_A, props={"relay_context": "{}"})  # Relay's own props prove the client
        self.assertEqual(topic_sessions.topic_root(fake_adapter(), relay_post, nobody), TOPIC_A)

    def test_switch(self):
        for value, on in (("", True), ("on", True), ("off", False), ("0", False), ("false", False), (" OFF ", False)):
            with self.subTest(value=value):
                self.assertIs(topic_sessions.enabled(value), on)


class ProfileTests(unittest.TestCase):
    def test_owner_profile_wins(self):
        self.assertEqual(topic_sessions.adapter_profile(fake_adapter(owner="relaybrowser")), "relaybrowser")

    def test_primary_adapter_is_the_runners_primary_profile(self):
        adapter = fake_adapter()
        adapter.gateway_runner = SimpleNamespace(_primary_profile_name="work")
        self.assertEqual(topic_sessions.adapter_profile(adapter), "work")

    def test_primary_adapter_without_runner_is_default(self):
        with mock.patch.dict(sys.modules, {"gateway.run": None}):
            self.assertEqual(topic_sessions.adapter_profile(fake_adapter()), "default")


# --- the wrapper and its registry ------------------------------------------------------------------------------

class InstallTests(FreshState):
    def run_post(self, adapter, event):
        asyncio.run(adapter.handle_message(event))

    def test_wraps_for_its_own_profile_only_and_restores_on_unload(self):
        modules, Base, seen = fake_base_module()
        original = Base.handle_message
        with mock.patch.dict(sys.modules, modules):
            uninstall = topic_sessions.install("relaybrowser")
            self.assertIsNot(Base.handle_message, original)
            self.assertIs(Base.handle_message.__wrapped__, original)
            self.run_post(Base(owner="relaybrowser"), post_event(TOPIC_A))
            self.run_post(Base(owner=None), post_event(TOPIC_B))  # production's adapter, same process
            self.run_post(Base(owner="relaybrowser", platform="telegram"), post_event(TOPIC_B))
            self.assertEqual(seen, [("relaybrowser", TOPIC_A), ("default", None), ("relaybrowser", None)])
            uninstall()
            self.assertIs(Base.handle_message, original)

    def test_two_profiles_share_one_wrapper(self):
        modules, Base, seen = fake_base_module()
        original = Base.handle_message
        with mock.patch.dict(sys.modules, modules):
            off_default = topic_sessions.install("default")
            wrapper = Base.handle_message
            off_dev = topic_sessions.install("relaybrowser")
            self.assertIs(Base.handle_message, wrapper)  # no double wrap
            self.run_post(Base(owner=None), post_event(TOPIC_A))
            self.run_post(Base(owner="relaybrowser"), post_event(TOPIC_B))
            off_default()
            self.assertIs(Base.handle_message, wrapper)  # the dev profile still uses it
            self.run_post(Base(owner=None), post_event(TOPIC_A))
            self.run_post(Base(owner="relaybrowser"), post_event(TOPIC_B))
            off_dev()
            self.assertIs(Base.handle_message, original)
            self.assertEqual(seen, [("default", TOPIC_A), ("relaybrowser", TOPIC_B), ("default", None),
                                    ("relaybrowser", TOPIC_B)])

    def test_reload_replaces_the_profiles_rewrite(self):
        modules, Base, seen = fake_base_module()
        with mock.patch.dict(sys.modules, modules):
            old = topic_sessions.install("relaybrowser", lambda a, e: False)
            new = topic_sessions.install("relaybrowser")  # the new copy loads before the old one's unload runs
            old()  # the old copy's unload must not remove the new copy's rewrite
            self.run_post(Base(owner="relaybrowser"), post_event(TOPIC_A))
            self.assertEqual(seen, [("relaybrowser", TOPIC_A)])
            new()

    def test_a_later_wrapper_is_kept_on_unload(self):
        modules, Base, seen = fake_base_module()
        with mock.patch.dict(sys.modules, modules):
            uninstall = topic_sessions.install("relaybrowser")
            ours = Base.handle_message

            async def someone_elses(self, event):
                return await ours(self, event)
            Base.handle_message = someone_elses
            uninstall()
            self.assertIs(Base.handle_message, someone_elses)
            self.run_post(Base(owner="relaybrowser"), post_event(TOPIC_A))
            self.assertEqual(seen, [("relaybrowser", None)])  # ours is now a pass-through

    def test_a_failing_rewrite_never_drops_the_post(self):
        modules, Base, seen = fake_base_module()

        def broken(adapter, event):
            raise RuntimeError("boom")
        with mock.patch.dict(sys.modules, modules):
            uninstall = topic_sessions.install("relaybrowser", broken)
            with self.assertLogs(topic_sessions.logger, "WARNING"):
                self.run_post(Base(owner="relaybrowser"), post_event(TOPIC_A))
            self.assertEqual(seen, [("relaybrowser", None)])
            uninstall()

    def test_no_hermes_no_install(self):
        with mock.patch.dict(sys.modules, {"gateway": None, "gateway.platforms": None, "gateway.platforms.base": None}):
            self.assertIsNone(topic_sessions.install("default"))

    def test_an_installed_wrapper_serves_another_copys_entry(self):
        """Another profile's copy (maybe another version) adds its entry to the wrapper the first copy installed; the
        entry's own code decides."""
        modules, Base, seen = fake_base_module()
        with mock.patch.dict(sys.modules, modules):
            first = topic_sessions.install("default")
            wrapper = Base.handle_message
            calls = []

            def other_copy(adapter, event):
                calls.append(adapter._owner_profile)
                return False
            second = topic_sessions.install("relaybrowser", other_copy)
            self.assertIs(Base.handle_message, wrapper)
            self.run_post(Base(owner=None), post_event(TOPIC_A))
            self.run_post(Base(owner="relaybrowser"), post_event(TOPIC_B))
            self.assertEqual(calls, [None, "relaybrowser"])  # every entry sees every message and picks its own
            self.assertEqual(seen, [("default", TOPIC_A), ("relaybrowser", None)])
            first()
            second()

    def test_no_unload_hook_no_install(self):
        modules, Base, seen = fake_base_module()
        original = Base.handle_message

        def refuse(callback):
            raise RuntimeError("load deadline passed")
        ctx = SimpleNamespace(profile_name="relaybrowser", on_unload=refuse)
        with mock.patch.dict(sys.modules, modules), mock.patch.dict(os.environ, {topic_sessions.SWITCH: ""}), \
                mock.patch("relay_browser._secret", return_value=""):
            topic_sessions.register(ctx)
        self.assertIs(Base.handle_message, original)

    def test_relay_clients_off_means_off(self):
        modules, Base, seen = fake_base_module()
        original = Base.handle_message
        ctx = SimpleNamespace(profile_name="relaybrowser", on_unload=lambda cb: None)
        with mock.patch.dict(sys.modules, modules), \
                mock.patch.dict(os.environ, {topic_sessions.SWITCH: "", "RELAY_BROWSER_RELAY_CLIENTS": "off"}):
            topic_sessions.register(ctx)
        self.assertIs(Base.handle_message, original)

    def test_register_honours_the_switch_and_unload(self):
        modules, Base, seen = fake_base_module()
        original = Base.handle_message
        unloads = []
        ctx = SimpleNamespace(profile_name="relaybrowser", on_unload=unloads.append)
        with mock.patch.dict(sys.modules, modules):
            with mock.patch.dict(os.environ, {topic_sessions.SWITCH: "off"}):
                topic_sessions.register(ctx)
            self.assertIs(Base.handle_message, original)
            self.assertEqual(unloads, [])
            with mock.patch.dict(os.environ, {topic_sessions.SWITCH: ""}), \
                    mock.patch("relay_browser._secret", return_value=""):
                topic_sessions.register(ctx)
            self.assertIsNot(Base.handle_message, original)
            self.assertEqual(len(unloads), 1)
            unloads[0]()
            self.assertIs(Base.handle_message, original)

    def test_the_plugin_registers_it(self):
        source = (Path(topic_sessions.__file__).parent / "__init__.py").read_text()
        self.assertIn("topic_sessions.register(ctx)", source)


# --- real Hermes ------------------------------------------------------------------------------------------------

HERMES = Path(os.environ.get("HERMES_AGENT_DIR", str(Path.home() / ".hermes" / "hermes-agent")))


def _hermes_available() -> bool:
    if not (HERMES / "gateway" / "platforms" / "base.py").is_file():
        return False
    return importlib.util.find_spec("aiohttp") is not None and importlib.util.find_spec("yaml") is not None


@unittest.skipUnless(_hermes_available(), "needs a Hermes checkout and its interpreter (HERMES_AGENT_DIR)")
class RealHermesTests(FreshState):
    """The real gateway path: ``MattermostAdapter._handle_ws_event`` → ``BasePlatformAdapter.handle_message`` (session
    key, busy guard) with the adapter as committed (top-level DM post: no thread)."""

    @classmethod
    def setUpClass(cls):
        # Everything Hermes adds (its checkout on sys.path, its modules, environment) is taken back afterwards: a
        # later test must not import Hermes' ``tools`` by accident (apps' folder lookup then asks Hermes' file tools).
        cls._saved_path, cls._saved_modules, cls._saved_env = list(sys.path), set(sys.modules), dict(os.environ)
        # The default data root: another HERMES_HOME makes Hermes prepare a runtime for it and relaunch.
        cls._home = tempfile.TemporaryDirectory()
        try:
            if str(HERMES) not in sys.path:
                sys.path.insert(0, str(HERMES))
            head = subprocess.run(["git", "-C", str(HERMES), "show", "HEAD:plugins/platforms/mattermost/adapter.py"],
                                  capture_output=True, text=True, check=True).stdout
            path = Path(cls._home.name) / "mm_adapter_head.py"
            path.write_text(head)
            spec = importlib.util.spec_from_file_location("relay_test_mm_adapter_head", path)
            cls.mm = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(cls.mm)
            from gateway.platforms.base import BasePlatformAdapter
            cls.Base = BasePlatformAdapter
            why = cls._harness_problem()
        except Exception as e:  # a Hermes these tests can't load
            why = f"can't load this Hermes's Mattermost adapter: {type(e).__name__}: {e}"
        if why:
            cls._restore()
            raise unittest.SkipTest(why)

    @classmethod
    def _harness_problem(cls) -> str:
        """Why these tests can't judge this Hermes, or "". They stub the two exits of ``handle_message`` (a new run,
        the busy path); two posts to a flat bot share the DM's session, so they must take one each. Another Hermes
        (an older checkout routes busy posts elsewhere) can't be judged by these stubs."""
        original = cls.Base.__dict__["handle_message"]
        try:
            a = cls.adapter(cls, "off")
            cls.post(cls, a, TOPIC_A)
            cls.post(cls, a, TOPIC_B)
        finally:
            cls.Base.handle_message = original
        if (len(a.started), len(a.busy)) != (1, 1):
            return (f"{HERMES}'s handle_message does not route a busy post through _handle_message_while_active "
                    f"(started {len(a.started)}, busy {len(a.busy)}): these tests stub that shape (Hermes 3e33ec2a9d)")
        return ""

    @classmethod
    def _restore(cls):
        sys.path[:] = cls._saved_path
        root = str(HERMES.resolve())
        for name in set(sys.modules) - cls._saved_modules:
            module = sys.modules.get(name)
            places = [getattr(module, "__file__", None) or "", *list(getattr(module, "__path__", None) or [])]
            if name.startswith("relay_test_mm_adapter") or any(
                    str(place) and str(Path(str(place)).resolve()).startswith(root) for place in places):
                del sys.modules[name]
        for key in set(os.environ) - set(cls._saved_env):
            del os.environ[key]
        os.environ.update(cls._saved_env)
        cls._home.cleanup()

    @classmethod
    def tearDownClass(cls):
        cls._restore()

    def setUp(self):
        super().setUp()
        self.original = self.Base.__dict__["handle_message"]
        self.addCleanup(setattr, self.Base, "handle_message", self.original)

    def adapter(self, reply_mode="thread", owner=None):
        from gateway.config import PlatformConfig
        a = self.mm.MattermostAdapter(PlatformConfig(enabled=True, token="t", extra={"url": "https://mm.example"}))
        a._reply_mode, a._bot_user_id, a._bot_username = reply_mode, "bot", "hermes-bot"
        a._is_sender_authorized = lambda *args, **kwargs: True
        if owner:
            a.set_owner_profile(owner)
        a._message_handler = lambda event: None
        a.started, a.busy = [], []

        def start(event, key):
            a.started.append((key, event))
            a._active_sessions[key] = asyncio.Event()  # the run is going
            return True

        async def busy(event, key):
            a.busy.append((key, event))
        a._start_session_processing = start
        a._handle_message_while_active = busy
        return a

    def post(self, a, post_id, root="", text="hi"):
        data = {"post": json.dumps({"id": post_id, "channel_id": CHAT, "user_id": PERSON, "message": text,
                                    "root_id": root}), "channel_type": "D", "sender_name": "@carol"}
        asyncio.run(a._handle_ws_event({"event": "posted", "data": data}))

    def test_without_the_fix_a_new_topic_redirects_the_running_one(self):
        a = self.adapter()
        self.post(a, TOPIC_A, text="buy a PlayStation code")
        self.post(a, TOPIC_B, text="order groceries")
        self.assertEqual(len(a.started), 1)
        self.assertEqual(len(a.busy), 1)
        self.assertEqual(a.busy[0][0], a.started[0][0])  # topic B lands in topic A's running session
        self.assertTrue(a.started[0][0].endswith(":dm:" + CHAT))

    def test_with_the_fix_topics_run_side_by_side(self):
        uninstall = topic_sessions.install("default")
        self.addCleanup(uninstall)
        a = self.adapter()
        self.post(a, TOPIC_A, text="buy a PlayStation code")
        self.post(a, TOPIC_B, text="order groceries")
        self.assertEqual(a.busy, [])
        (key_a, event_a), (key_b, event_b) = a.started
        self.assertEqual(key_a, f"agent:main:mattermost:dm:{CHAT}:{TOPIC_A}")
        self.assertEqual(key_b, f"agent:main:mattermost:dm:{CHAT}:{TOPIC_B}")
        self.assertEqual((event_a.source.thread_id, event_b.source.thread_id), (TOPIC_A, TOPIC_B))
        # The runner keys the turn the same way (gateway/session.py build_session_key).
        from gateway.session import build_session_key
        self.assertEqual(build_session_key(event_b.source), key_b)

        # A post in the same topic while its run goes: that topic's busy path (it may redirect its own run).
        self.post(a, REPLY, root=TOPIC_A, text="actually, Turkey, 1500 lira")
        self.assertEqual([key for key, _ in a.busy], [key_a])
        self.assertEqual(a.busy[0][1].source.thread_id, TOPIC_A)

    def test_top_level_commands_keep_the_dm_session(self):
        """A top-level /stop is keyed to the DM, as before, so the chat-wide stop still reaches every topic's run."""
        uninstall = topic_sessions.install("default")
        self.addCleanup(uninstall)
        a = self.adapter()
        self.post(a, TOPIC_A, text="buy a PlayStation code")
        self.post(a, TOPIC_B, text="/stop")
        keys = [key for key, _ in a.started]
        self.assertEqual(keys, [f"agent:main:mattermost:dm:{CHAT}:{TOPIC_A}", f"agent:main:mattermost:dm:{CHAT}"])
        self.assertIsNone(a.started[1][1].source.thread_id)

    def test_flat_bot_keeps_the_dm_session(self):
        uninstall = topic_sessions.install("default")
        self.addCleanup(uninstall)
        a = self.adapter("off")
        self.post(a, TOPIC_A)
        self.assertEqual(a.started[0][0], f"agent:main:mattermost:dm:{CHAT}")

    def test_only_the_profile_that_loaded_the_plugin(self):
        uninstall = topic_sessions.install("relaybrowser")
        self.addCleanup(uninstall)
        dev, prod = self.adapter(owner="relaybrowser"), self.adapter()
        for a in (dev, prod):
            self.post(a, TOPIC_A)
            self.post(a, TOPIC_B)
        self.assertEqual([key for key, _ in dev.started], [f"agent:relaybrowser:mattermost:dm:{CHAT}:{TOPIC_A}",
                                                           f"agent:relaybrowser:mattermost:dm:{CHAT}:{TOPIC_B}"])
        self.assertEqual(len(prod.started), 1)  # production unchanged until its own plugin has the fix
        self.assertEqual(len(prod.busy), 1)

    def test_answers_and_status_posts_go_into_the_topic(self):
        """The runner sends with ``metadata={"thread_id": source.thread_id}`` (gateway/run_turn.py); the adapter makes
        that the post's ``root_id``."""
        uninstall = topic_sessions.install("default")
        self.addCleanup(uninstall)
        a = self.adapter()
        self.post(a, TOPIC_B)
        source = a.started[0][1].source
        sent = []

        async def api_post(path, payload):
            sent.append(payload)
            return {"id": "n" * 26}

        async def api_get(path):
            return {"id": TOPIC_B, "root_id": ""}
        a._api_post, a._api_get = api_post, api_get
        asyncio.run(a.send(CHAT, "⏳ Working — 3 min", metadata={"thread_id": source.thread_id}))
        self.assertEqual(sent[0]["root_id"], TOPIC_B)

    def test_a_hermes_that_threads_dm_posts_itself_is_left_alone(self):
        """The core fix (upstream/mattermost-dm-thread-sessions.patch, also in the checkout's working tree when it
        carries it): the post arrives threaded and the entry does nothing."""
        working = HERMES / "plugins" / "platforms" / "mattermost" / "adapter.py"
        text = working.read_text()
        if 'if not thread_id and self._reply_mode == "thread" and post_id:' not in text:
            self.skipTest("the checkout's adapter does not thread DM top-level posts")
        spec = importlib.util.spec_from_file_location("relay_test_mm_adapter_fixed", working)
        fixed = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixed)
        results = []
        entry = topic_sessions.entry_for("default")
        uninstall = topic_sessions.install("default", lambda adapter, event: results.append(entry(adapter, event)))
        self.addCleanup(uninstall)
        self.mm, saved = fixed, self.mm
        try:
            a = self.adapter()
        finally:
            self.mm = saved
        self.post(a, TOPIC_A)
        self.assertEqual(results, [False])
        self.assertEqual(a.started[0][0], f"agent:main:mattermost:dm:{CHAT}:{TOPIC_A}")


if __name__ == "__main__":
    unittest.main()
