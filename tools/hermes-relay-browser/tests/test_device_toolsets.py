"""The same agent and DM can receive turns from several devices."""
import sys
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import relay_browser as rb  # noqa: E402
from relay_browser import context, device_tools as gate, phone, relay_client  # noqa: E402


def source(post, **overrides):
    args = dict(message_id=post, chat_type="dm", chat_id="C", user_id="U", profile="qa",
                platform=SimpleNamespace(value="mattermost"), is_bot=False)
    return SimpleNamespace(**{**args, **overrides})


def dispatch(post, capabilities=None, device="test-host", actor="U", channel="C"):
    raw = {"id": post, "channel_id": channel, "user_id": actor,
           "props": {"relay_device": device, "relay_capabilities": capabilities}}
    s = source(post)
    context.on_dispatch(event=SimpleNamespace(source=s, raw_message=raw))
    return s


class DeviceToolsTest(unittest.TestCase):
    def setUp(self):
        for p in (mock.patch.object(context, "_stash", {}), mock.patch.object(context, "_log")):
            p.start()
            self.addCleanup(p.stop)

    def test_one_message_only(self):
        self.assertIn("phone", gate.for_source(dispatch("a", ["phone"])))
        self.assertFalse(gate.for_source(dispatch("b")))
        self.assertFalse(gate.for_source(dispatch("c", ["phone"], device="")))
        self.assertFalse(gate.for_source(dispatch("d", ["phone"], actor="someone")))
        self.assertFalse(gate.for_source(dispatch("e", ["phone"], channel="other")))
        self.assertFalse(gate.for_source(source("a", chat_id="another")))
        self.assertFalse(gate.for_source(source("a", is_bot=True)))
        self.assertFalse(gate.for_source(source("a", chat_type="group")))
        self.assertFalse(gate.for_source(source("a", user_id="another")))
        self.assertFalse(gate.for_source(source("missing")))
        for raw in ("phone", {"phone": True}, [], 1, None):
            self.assertFalse(gate.for_source(dispatch("bad", raw)))
        self.assertFalse(gate.available("a", "C", "U", time.time() + context._STASH_TTL_S + 1))

    def test_unavailable_stale_tool_handler_never_contacts_another_device(self):
        dispatch("m")
        values = {"HERMES_SESSION_USER_ID": "U", "HERMES_SESSION_CHAT_ID": "C",
                  "HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_MESSAGE_ID": "m"}
        with mock.patch.object(rb, "_session", side_effect=lambda k: values.get(k, "")), \
                mock.patch.object(phone, "_run", return_value='{"ok":true}') as run:
            self.assertFalse(phone.available())
            self.assertIn("unavailable", phone._handler("client_phone_open", "phone_open", 10)({}))
            run.assert_not_called()
            dispatch("n", ["phone"])
            values["HERMES_SESSION_MESSAGE_ID"] = "n"
            self.assertTrue(phone.available())
            values["HERMES_SESSION_MESSAGE_ID"] = "m"
            self.assertFalse(phone.available())

    def test_concurrent_turns_and_reload(self):
        class Runner:
            def _delivery_adapter_for(self, s):
                return SimpleNamespace(_owner_profile=s.profile)

            def _resolve_turn_toolsets(self, user_config, source, platform_key):
                return ["relay_browser", "relay_phone"], ["private"]

        original = Runner._resolve_turn_toolsets
        first = gate.install(Runner, "qa", gate.for_source)
        remove = gate.install(Runner, "qa", lambda s: gate.for_source(s))
        first()
        runner = Runner()
        a, b = dispatch("a", ["phone"]), dispatch("b")
        try:
            def allowed(s):
                active, disabled = runner._resolve_turn_toolsets({}, s, "mattermost")
                self.assertIn("private", disabled)
                self.assertIn("relay_browser", active)
                self.assertEqual("relay_phone" in active, "relay_phone" not in disabled)
                return "relay_phone" in active
            with ThreadPoolExecutor(max_workers=4) as pool:
                self.assertEqual(list(pool.map(allowed, [a, b] * 30)), [True, False] * 30)
            self.assertFalse(allowed(source("a", profile="other")))
            self.assertEqual(gate.filter_toolsets((["other"], ["relay_phone"]), {"phone"}),
                             (["other"], ["relay_phone"]))
        finally:
            remove()
        self.assertIs(Runner._resolve_turn_toolsets, original)

    def test_unconditional_skill_has_no_other_app_instructions(self):
        skill = (Path(rb.__file__).parent.parent / "skills/relay/SKILL.md").read_text()
        for text in (skill, relay_client.hint()):
            self.assertNotIn("client_phone_", text)
            self.assertNotIn("relay_phone", text)
