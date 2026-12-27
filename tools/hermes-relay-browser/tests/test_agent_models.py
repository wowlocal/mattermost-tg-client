"""Tests of the agent's model and provider (relay_browser/agent_models.py, docs/relay-agent-models.md).

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_agent_models -v
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import agent_bridge, agent_models  # noqa: E402

PERSON = "p" * 26
OTHER = "o" * 26
DM = "d" * 26
ROOT = "r" * 26

CODEX = {"slug": "openai-codex", "name": "ChatGPT or Codex Subscription", "is_current": True,
         "models": ["gpt-6.2-sol", "gpt-6-luna"], "total_models": 2}
CLOUDRU = {"slug": "cloudru", "name": "Cloud.ru", "is_current": False,
           "models": ["GigaChat/GigaChat-4-708B-A41", "GigaChat/GigaChat-4-37B-A3"], "total_models": 2}


class _Info:
    def __init__(self, name, context, tools, out_cost=0.0, reasoning=False):
        self.name, self.context_window, self.tool_call = name, context, tools
        self.cost_output, self.reasoning = out_cost, reasoning

    def has_cost_data(self):
        return self.cost_output > 0

    def supports_vision(self):
        return False


class _Result:
    success = True
    error_message = ""
    warning_message = ""

    def __init__(self, model, provider):
        self.new_model, self.target_provider = model, provider


class FakeRunner:
    def __init__(self):
        self.overrides: dict = {}
        self.loop = asyncio.new_event_loop()
        self._gateway_loop = self.loop
        threading.Thread(target=self.loop.run_forever, daemon=True).start()
        self.sessions = []

    def stop(self):
        self.loop.call_soon_threadsafe(self.loop.stop)


class FakeHermes(agent_models.Hermes):
    """Hermes as this module sees it: config as JSON in a temp dir, the runner's override map, the allowlist."""

    def __init__(self, home: Path, runner=None):
        self._home = home
        self._runner = runner
        self.secrets = {"MATTERMOST_ALLOWED_USERS": PERSON}
        self.resolved = []
        self.chat_calls = []
        self.gateway_verdict = None  # no live gateway: the env allowlists decide
        (home / "config.yaml").write_text(json.dumps({"model": {"default": "gpt-6.2-sol", "provider": "openai-codex",
                                                                "base_url": "https://chatgpt.com/backend-api/codex"},
                                                      "providers": {"cloudru": {"name": "Cloud.ru", "base_url": "https://llm.example/v1"}},
                                                      "model_overrides": {"custom:cloudru": {
                                                          "GigaChat/GigaChat-4-708B-A41": {"context_window": 1000000,
                                                                                           "supports_tools": True,
                                                                                           "cost": {"input": 0, "output": 0}}}},
                                                      "other": {"kept": True}}))

    def home(self):
        return self._home

    def config(self):
        return json.loads((self._home / "config.yaml").read_text())

    def secret(self, name):
        return self.secrets.get(name, "")

    def providers(self, cfg, refresh):
        return [CODEX, CLOUDRU]

    def model_info(self, provider, model, cfg):
        return {"gpt-6.2-sol": _Info("GPT-6.2 Sol", 400000, True, 20.0, True),
                "GigaChat/GigaChat-4-37B-A3": _Info("GigaChat 4 37B", 262144, True, 2.2, True)}.get(model)

    def resolve(self, cfg, model, provider):
        self.resolved.append((model, provider))
        if model == "nope":
            return None, "Model 'nope' not found on custom:cloudru"
        return _Result(model, provider or "openai-codex"), None

    def persist(self, result, path):
        cfg = json.loads(path.read_text())
        # Hermes's writer: the new route, the old endpoint's base_url dropped.
        cfg["model"] = {"default": result.new_model, "provider": result.target_provider}
        path.write_text(json.dumps(cfg))

    def read_raw(self, path):
        return json.loads(path.read_text())

    def write_model_block(self, path, expected, block):
        cfg = json.loads(path.read_text())
        if cfg.get("model") != expected:
            return False
        cfg["model"] = block
        path.write_text(json.dumps(cfg))
        return True

    def runner(self):
        return self._runner

    def config_lock(self):
        return contextlib.nullcontext()

    def authorized(self, runner, home, channel, person, username):
        return self.gateway_verdict

    async def chat_switch(self, runner, entry, home, model, provider):
        self.chat_calls.append((entry.session_key, model, provider))
        previous = runner.overrides.get(entry.session_key)
        if model is None:
            runner.overrides.pop(entry.session_key, None)
            return {"previous": previous, "value": None}
        if model == "nope":
            raise agent_models.Refused("model_resolution_failed", "Model 'nope' not found")
        runner.overrides[entry.session_key] = {"provider": provider, "model": model}
        return {"previous": previous, "value": {"provider": provider, "model": model}}

    def chat_override(self, runner, key):
        return runner.overrides.get(key)

    def sessions(self, runner):
        return runner.sessions

    def session(self, runner, key):
        return next((s for s in runner.sessions if s.session_key == key), None)

    def running_model(self, runner, key):
        return "gpt-6.2-sol"


def _entry(key, thread=None, user=PERSON, chat=DM):
    return SimpleNamespace(session_key=key, origin=SimpleNamespace(platform=SimpleNamespace(value="mattermost"),
                                                                   chat_id=chat, thread_id=thread, user_id=user))


def _call(op, args=None, user=PERSON):
    return {"id": "c1", "kind": "agent_settings", "user_id": user, "channel_id": DM, "name": op,
            "request": {"kind": "agent_settings", "op": op, "args": args or {}, "from": {"id": user, "username": "carol"}}}


class AgentModelsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.runner = FakeRunner()
        self.runner.sessions = [_entry("agent:main:mattermost:dm:" + DM + ":" + ROOT, thread=ROOT),
                                _entry("agent:main:mattermost:dm:" + DM)]
        self.fake = FakeHermes(self.home, self.runner)
        patcher = mock.patch.object(agent_models, "hermes", self.fake)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.runner.stop)
        self.addCleanup(self.tmp.cleanup)
        agent_models._catalogs.clear()
        agent_models._undo.clear()
        self.bridge = SimpleNamespace(home=self.home)

    def handle(self, op, args=None, user=PERSON):
        return agent_models.handle_call(self.bridge, _call(op, args, user))

    # get

    def test_get_lists_providers_models_and_current(self):
        out = self.handle("get", {"chat": {"root_id": ROOT}})
        self.assertTrue(out["ok"], out)
        setting = out["settings"][0]
        self.assertEqual(setting["id"], "agent.model")
        self.assertEqual(setting["scopes"], ["default", "chat"])
        self.assertEqual(setting["default"], {"provider": "openai-codex", "model": "gpt-6.2-sol",
                                              "provider_name": "ChatGPT or Codex Subscription"})
        self.assertIsNone(setting["chat"])
        self.assertEqual([p["id"] for p in setting["providers"]], ["openai-codex", "cloudru"])
        giga = setting["providers"][1]["models"]
        self.assertEqual(giga[0], {"id": "GigaChat/GigaChat-4-708B-A41", "context": 1000000, "tools": True, "price": "free"})
        self.assertEqual(giga[1], {"id": "GigaChat/GigaChat-4-37B-A3", "title": "GigaChat 4 37B", "context": 262144,
                                   "tools": True, "reasoning": True, "price": "$$"})
        self.assertEqual(setting["providers"][0]["models"][0]["price"], "$$$")
        self.assertEqual(setting["running"], "gpt-6.2-sol")

    def test_providers_order_current_then_own_then_built_in(self):
        nous = {"slug": "nous", "name": "Nous Portal", "is_current": False, "models": ["a/b"], "total_models": 1}
        own = dict(CLOUDRU, is_user_defined=True)
        with mock.patch.object(self.fake, "providers", return_value=[nous, CODEX, own]):
            rows = self.handle("get", {"refresh": True})["settings"][0]["providers"]
        self.assertEqual([p["id"] for p in rows], ["openai-codex", "cloudru", "nous"])

    def test_get_without_a_session_in_that_topic_offers_default_only(self):
        out = self.handle("get", {"chat": {"root_id": "x" * 26}})
        self.assertEqual(out["settings"][0]["scopes"], ["default"])
        self.assertFalse(out["settings"][0]["chat_available"])
        self.assertEqual(out["settings"][0]["chat_unavailable"], "no_session")
        # No chat asked (Settings): default only too, and nothing to explain.
        got = self.handle("get")["settings"][0]
        self.assertEqual(got["scopes"], ["default"])
        self.assertNotIn("chat_unavailable", got)

    def test_catalog_is_cached_and_refresh_reads_again(self):
        with mock.patch.object(self.fake, "providers", wraps=self.fake.providers) as providers:
            self.handle("get")
            self.handle("get")
            self.assertEqual(providers.call_count, 1)
            self.handle("get", {"refresh": True})
            self.assertEqual(providers.call_count, 2)
            self.assertTrue(providers.call_args.args[1])

    def test_only_an_allowed_person(self):
        out = self.handle("get", user=OTHER)
        self.assertEqual(out, {"ok": False, "error": "forbidden",
                               "detail": "only a person this agent works for may change its settings"})
        self.fake.secrets = {"MATTERMOST_ALLOWED_USERS": "@carol, bob"}  # by username
        self.assertTrue(self.handle("get", user=OTHER)["ok"])
        self.fake.secrets = {}  # no allowlist and no allow-all: nobody
        self.assertEqual(self.handle("get")["error"], "forbidden")
        self.fake.secrets = {"GATEWAY_ALLOW_ALL_USERS": "true"}
        self.assertTrue(self.handle("get")["ok"])
        # Allow-all wins over a list that does not name the person, as in Hermes.
        self.fake.secrets = {"MATTERMOST_ALLOW_ALL_USERS": "1", "MATTERMOST_ALLOWED_USERS": "someone"}
        self.assertTrue(self.handle("get")["ok"])
        # With a live gateway its verdict decides (pairing included), either way.
        self.fake.secrets = {}
        self.fake.gateway_verdict = True
        self.assertTrue(self.handle("get")["ok"])
        self.fake.secrets = {"MATTERMOST_ALLOWED_USERS": PERSON}
        self.fake.gateway_verdict = False
        self.assertEqual(self.handle("get")["error"], "forbidden")

    # set: for all chats

    def test_set_default_writes_config_through_hermes_with_a_backup_and_undo_restores_exactly(self):
        before = (self.home / "config.yaml").read_text()
        out = self.handle("set", {"setting": "agent.model", "scope": "default",
                                  "value": {"provider": "cloudru", "model": "GigaChat/GigaChat-4-708B-A41"}})
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["value"], {"provider": "cloudru", "model": "GigaChat/GigaChat-4-708B-A41",
                                        "provider_name": "Cloud.ru"})
        self.assertEqual(out["previous"]["model"], "gpt-6.2-sol")
        self.assertEqual(self.fake.resolved, [("GigaChat/GigaChat-4-708B-A41", "cloudru")])
        cfg = json.loads((self.home / "config.yaml").read_text())
        self.assertEqual(cfg["model"], {"default": "GigaChat/GigaChat-4-708B-A41", "provider": "cloudru"})
        self.assertEqual(cfg["other"], {"kept": True})
        backups = list((self.home / "backups" / "relay-agent-model").glob("config.yaml.*"))
        self.assertEqual(len(backups), 1)
        self.assertEqual(backups[0].read_text(), before)
        self.assertEqual(oct(backups[0].stat().st_mode & 0o777), "0o600")
        # Undo: the old block comes back byte for byte (base_url too, which the pick dropped).
        undo = self.handle("set", {"scope": "default", "undo_id": out["undo_id"],
                                   "value": {"provider": "openai-codex", "model": "gpt-6.2-sol"}})
        self.assertTrue(undo["ok"] and undo["restored"], undo)
        self.assertEqual(json.loads((self.home / "config.yaml").read_text()), json.loads(before))
        self.assertEqual(len(self.fake.resolved), 1)  # no second resolution

    def test_undo_survives_a_reload_of_the_plugin(self):
        before = (self.home / "config.yaml").read_text()
        out = self.handle("set", {"scope": "default", "value": {"provider": "cloudru", "model": "GigaChat/GigaChat-4-708B-A41"}})
        agent_models._undo.clear()  # a plugin reload or a gateway restart: only the record on disk is left
        record = json.loads((self.home / "backups" / "relay-agent-model" / "undo.json").read_text())
        self.assertIn(out["undo_id"], record)
        self.assertEqual(oct((self.home / "backups" / "relay-agent-model" / "undo.json").stat().st_mode & 0o777), "0o600")
        undo = self.handle("set", {"scope": "default", "undo_id": out["undo_id"], "value": out["previous"]})
        self.assertTrue(undo.get("restored"), undo)
        self.assertEqual(json.loads((self.home / "config.yaml").read_text()), json.loads(before))
        # Used once.
        self.assertNotIn(out["undo_id"], json.loads((self.home / "backups" / "relay-agent-model" / "undo.json").read_text()))

    def test_an_inline_key_in_model_is_never_dropped(self):
        cfg = json.loads((self.home / "config.yaml").read_text())
        cfg["model"]["api_key"] = "sk-inline"
        (self.home / "config.yaml").write_text(json.dumps(cfg))
        out = self.handle("set", {"scope": "default", "value": {"provider": "cloudru", "model": "GigaChat/GigaChat-4-708B-A41"}})
        self.assertEqual(out["error"], "inline_key")
        self.assertEqual(json.loads((self.home / "config.yaml").read_text())["model"]["api_key"], "sk-inline")
        self.assertNotIn("sk-inline", json.dumps(out))

    def test_too_little_time_left_changes_nothing(self):
        call = _call("set", {"scope": "chat", "chat": {"root_id": ROOT}, "value": {"provider": "cloudru", "model": "m"}})
        call["remaining_ms"] = 3000
        out = agent_models.handle_call(self.bridge, call)
        self.assertEqual(out["error"], "timeout")
        self.assertEqual(self.runner.overrides, {})
        call = _call("set", {"scope": "default", "value": {"provider": "cloudru", "model": "m"}})
        call["remaining_ms"] = 3000
        self.assertEqual(agent_models.handle_call(self.bridge, call)["error"], "timeout")
        self.assertFalse((self.home / "backups").exists())

    def test_another_profiles_session_in_the_dm_is_not_this_ones(self):
        self.runner.sessions = [_entry("agent:other:mattermost:dm:" + DM + ":" + ROOT, thread=ROOT)]
        self.assertEqual(self.handle("get", {"chat": {"root_id": ROOT}})["settings"][0]["scopes"], ["default"])

    def test_undo_after_another_change_is_a_normal_pick(self):
        out = self.handle("set", {"scope": "default", "value": {"provider": "cloudru", "model": "GigaChat/GigaChat-4-708B-A41"}})
        cfg = json.loads((self.home / "config.yaml").read_text())
        cfg["model"]["default"] = "GigaChat/GigaChat-4-37B-A3"  # a hand edit or another pick since
        (self.home / "config.yaml").write_text(json.dumps(cfg))
        undo = self.handle("set", {"scope": "default", "undo_id": out["undo_id"],
                                   "value": {"provider": "openai-codex", "model": "gpt-6.2-sol"}})
        self.assertTrue(undo["ok"], undo)
        self.assertNotIn("restored", undo)
        self.assertEqual(self.fake.resolved[-1], ("gpt-6.2-sol", "openai-codex"))

    def test_set_default_refusals(self):
        bad = self.handle("set", {"scope": "default", "value": {"provider": "cloudru", "model": "nope"}})
        self.assertEqual(bad["error"], "model_resolution_failed")
        self.assertIn("nope", bad["detail"])
        self.assertFalse((self.home / "backups").exists())  # nothing written, nothing backed up
        self.assertEqual(self.handle("set", {"scope": "default", "value": None})["error"], "bad_value")
        self.assertEqual(self.handle("set", {"setting": "agent.voice", "value": {}})["error"], "unknown_setting")
        self.assertEqual(self.handle("set", {"scope": "team", "value": {"model": "x"}})["error"], "bad_args")
        same = self.handle("set", {"scope": "default", "value": {"provider": "openai-codex", "model": "gpt-6.2-sol"}})
        self.assertTrue(same["unchanged"])

    # set: this chat

    def test_set_chat_records_the_session_override_and_null_resets_it(self):
        key = "agent:main:mattermost:dm:" + DM + ":" + ROOT
        out = self.handle("set", {"scope": "chat", "chat": {"root_id": ROOT},
                                  "value": {"provider": "cloudru", "model": "GigaChat/GigaChat-4-708B-A41"}})
        self.assertTrue(out["ok"], out)
        self.assertIsNone(out["previous"])
        self.assertEqual(self.runner.overrides[key], {"provider": "cloudru", "model": "GigaChat/GigaChat-4-708B-A41"})
        self.assertEqual(self.fake.chat_calls[-1][0], key)
        got = self.handle("get", {"chat": {"root_id": ROOT}})["settings"][0]
        self.assertEqual(got["chat"]["model"], "GigaChat/GigaChat-4-708B-A41")
        self.assertEqual(got["value"]["model"], "GigaChat/GigaChat-4-708B-A41")
        self.assertEqual(got["default"]["model"], "gpt-6.2-sol")  # the default is untouched
        reset = self.handle("set", {"scope": "chat", "chat": {"root_id": ROOT}, "value": None})
        self.assertTrue(reset["ok"], reset)
        self.assertEqual(reset["previous"]["model"], "GigaChat/GigaChat-4-708B-A41")
        self.assertEqual(reset["effective"]["model"], "gpt-6.2-sol")
        self.assertNotIn(key, self.runner.overrides)
        self.assertEqual(json.loads((self.home / "config.yaml").read_text())["model"]["default"], "gpt-6.2-sol")

    def test_set_chat_refusals(self):
        none = self.handle("set", {"scope": "chat", "chat": {"root_id": "x" * 26}, "value": {"model": "m"}})
        self.assertEqual(none["error"], "no_chat")
        bad = self.handle("set", {"scope": "chat", "chat": {"root_id": ROOT}, "value": {"model": "nope", "provider": "p"}})
        self.assertEqual(bad["error"], "model_resolution_failed")
        self.assertEqual(self.handle("set", {"scope": "chat", "value": {"model": "m"}})["error"], "bad_args")

    def test_another_persons_session_in_the_dm_is_not_theirs(self):
        self.runner.sessions = [_entry("k-other", thread=ROOT, user=OTHER)]
        self.assertEqual(self.handle("get", {"chat": {"root_id": ROOT}})["settings"][0]["scopes"], ["default"])

    # the bridge

    def test_bridge_routes_agent_settings_calls(self):
        bridge = agent_bridge.Bridge.__new__(agent_bridge.Bridge)
        bridge.home = self.home
        with mock.patch.object(agent_bridge.Bridge, "_config", return_value={}):
            out = bridge._execute(_call("get"))
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["settings"][0]["id"], "agent.model")

    # the tool

    def _tool(self, args, chat_type="dm", key=None):
        env = {"HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_CHAT_TYPE": chat_type,
               "HERMES_SESSION_KEY": key or "agent:main:mattermost:dm:" + DM + ":" + ROOT}
        with mock.patch.object(agent_models, "_session", side_effect=lambda name: env.get(name, "")):
            return json.loads(agent_models.relay_agent_model(args))

    def test_tool_status_list_set_reset(self):
        status = self._tool({"action": "status"})
        self.assertTrue(status["ok"])
        self.assertEqual(status["effective"]["model"], "gpt-6.2-sol")
        self.assertEqual(status["running_now"], "gpt-6.2-sol")
        self.assertNotIn("providers", status)
        listed = self._tool({"action": "list", "provider": "cloudru"})
        self.assertEqual([p["provider"] for p in listed["providers"]], ["cloudru"])
        self.assertEqual(listed["providers"][0]["models"][0], "GigaChat/GigaChat-4-708B-A41, 1M ctx, tools, free")
        switched = self._tool({"action": "set", "provider": "cloudru", "model": "GigaChat/GigaChat-4-708B-A41"})
        self.assertTrue(switched["ok"], switched)
        self.assertEqual(switched["scope"], "chat")
        self.assertIn("next reply", switched["guidance"])
        self.assertEqual(self._tool({"action": "status"})["this_chat"]["model"], "GigaChat/GigaChat-4-708B-A41")
        self.assertTrue(self._tool({"action": "reset"})["ok"])
        self.assertIsNone(self._tool({"action": "status"})["this_chat"])
        everywhere = self._tool({"action": "set", "scope": "default", "provider": "cloudru",
                                 "model": "GigaChat/GigaChat-4-37B-A3"})
        self.assertEqual(everywhere["scope"], "default")
        self.assertEqual(json.loads((self.home / "config.yaml").read_text())["model"]["default"], "GigaChat/GigaChat-4-37B-A3")

    def test_tool_refuses_outside_a_dm_and_outside_mattermost(self):
        out = self._tool({"action": "set", "model": "m", "provider": "p"}, chat_type="channel")
        self.assertEqual(out["error"], "forbidden")
        # A turn without a chat type (cron, a subagent) never changes the model either.
        self.assertEqual(self._tool({"action": "set", "model": "m", "provider": "p"}, chat_type="")["error"], "forbidden")
        self.assertTrue(self._tool({"action": "status"}, chat_type="channel")["ok"])  # reading is fine
        with mock.patch.object(agent_models, "_session", return_value=""):
            self.assertEqual(json.loads(agent_models.relay_agent_model({"action": "status"}))["error"], "unsupported")

    def test_the_turn_after_a_model_change_is_told(self):
        with mock.patch.object(agent_models, "_session", return_value="mattermost"):
            self.assertIsNone(agent_models.on_llm_call(session_id="s1", model="gpt-6.2-sol", platform="mattermost"))
            self.assertIsNone(agent_models.on_llm_call(session_id="s1", model="gpt-6.2-sol", platform="mattermost"))
            note = agent_models.on_llm_call(session_id="s1", model="cloudru-key2/gigachat-4-708b-a41", platform="mattermost")
            self.assertIn("cloudru-key2/gigachat-4-708b-a41", note["context"])
            self.assertIn("gpt-6.2-sol", note["context"])
            self.assertIsNone(agent_models.on_llm_call(session_id="s1", model="cloudru-key2/gigachat-4-708b-a41", platform="mattermost"))
            self.assertIsNone(agent_models.on_llm_call(session_id="s2", model="x", platform="telegram"))

    def test_register(self):
        tools = {}
        hooks = []
        agent_models.register(SimpleNamespace(register_tool=lambda **kw: tools.setdefault(kw["name"], kw),
                                              register_hook=lambda name, cb: hooks.append(name)))
        self.assertEqual(hooks, ["pre_llm_call"])
        self.assertEqual(tools["relay_agent_model"]["toolset"], "relay_browser")
        self.assertIn("status", tools["relay_agent_model"]["schema"]["parameters"]["properties"]["action"]["enum"])


if __name__ == "__main__":
    unittest.main()
