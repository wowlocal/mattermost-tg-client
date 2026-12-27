"""Private Relay profile operations on the shared, DM-only agent_settings route."""

import json
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from relay_browser import agent_models, agent_bridge  # noqa: E402


PERSON = "p" * 26
OTHER = "o" * 26


class ProfileSettingsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.path = self.home / "config.yaml"
        self.path.write_text(json.dumps({
            "model": {"provider": "custom:test", "default": "current"},
            "other": {"preserve": 42}, "skills": {"disabled": ["site-policy"],
                "platform_disabled": {"mattermost": ["search"], "telegram": ["review"]}}}))
        self.env = {"MATTERMOST_ALLOWED_USERS": PERSON}
        self.lock = threading.RLock()
        self.write_count = 0
        self.catalog = [
            {"load_name": name, "name": name, "description": "A test skill", "category": "writing",
             "path": "/private/file", "body": "RAW CODE"}
            for name in ["review", "search", "hermes-agent", "site-policy"]]
        self.policy = True
        self.runtime = SimpleNamespace(
            home=lambda: self.home, runner=lambda: None,
            config=lambda: json.loads(self.path.read_text()),
            authorized=lambda *a: True, config_lock=lambda: self.lock,
            secret=lambda name: self.env.get(name, ""))
        self.patch(mock.patch.object(agent_models, "hermes", self.runtime))
        modules = {
            "agent.skill_utils": SimpleNamespace(
                ESSENTIAL_SKILLS={"hermes-agent"}, parse_config_string_list=lambda s: s or [],
                get_disabled_skill_names=lambda _: self.runtime.config()["skills"]["platform_disabled"]["mattermost"]),
            "agent.prompt_builder": SimpleNamespace(clear_skills_system_prompt_cache=mock.Mock()),
            "agent.redact": SimpleNamespace(redact_for_egress=lambda s, **_: s.replace("secret-value", "***")),
            "tools.hosted_tool_policy": SimpleNamespace(host_feature_enabled=lambda name: self.policy),
            "tools.skills_tool": SimpleNamespace(_skill_catalog=lambda **_: self.catalog, clear_skills_cache=mock.Mock()),
            "tools.memory_tool": SimpleNamespace(get_builtin_memory_store_flags=lambda c: tuple(
                str(c.get("memory", {}).get(k, True)).lower() not in ("0", "false", "off")
                for k in ("memory_enabled", "user_profile_enabled"))),
            "tools.memory_tool_store": SimpleNamespace(
                MemoryStore=SimpleNamespace(_parse_entries=lambda s: [v.strip() for v in s.split("\n§\n") if v.strip()])),
            "hermes_cli.config": SimpleNamespace(get_config_path=lambda: self.path,
                require_readable_config_before_write=lambda p: json.loads(p.read_text()), atomic_config_replace=self.save),
        }
        self.patch(mock.patch.dict(sys.modules, modules))

    def patch(self, patcher):
        patcher.start()
        self.addCleanup(patcher.stop)

    def save(self, path, raw):
        self.write_count += 1
        # Mirror Hermes atomic_config_replace so readers never see a partially
        # written document while the other thread is updating a different skill.
        tmp = path.with_suffix(".next")
        tmp.write_text(json.dumps(raw))
        tmp.replace(path)

    def call(self, op, args=None, user=PERSON, requester=None, expires=30000):
        return agent_models.handle_call(SimpleNamespace(home=self.home), {
            "kind": "agent_settings", "user_id": user, "channel_id": "d" * 26, "remaining_ms": expires,
            "request": {"op": op, "from": {"id": requester or user, "username": "authorized"},
                        "args": args or {}}})

    def test_owner_only_even_when_gateway_accepts_more_users(self):
        for op in ("profile", "skills", "memory", "set_skill"):
            self.assertEqual(self.call(op, user=OTHER)["error"], "forbidden")
            self.assertEqual(self.call(op, requester=OTHER)["error"], "forbidden")
            with mock.patch.dict(self.env, {"MATTERMOST_ALLOW_ALL_USERS": "on"}):
                self.assertEqual(self.call(op)["error"], "forbidden")
            with mock.patch.dict(self.env, {"GATEWAY_ALLOWED_USERS": OTHER}):
                self.assertEqual(self.call(op)["error"], "forbidden")
            with mock.patch.dict(self.env, {"MATTERMOST_ALLOWED_USERS": PERSON + "," + OTHER}):
                self.assertEqual(self.call(op)["error"], "forbidden")
            with mock.patch.object(self.runtime, "home", lambda: self.home / "different"):
                self.assertEqual(self.call(op)["error"], "forbidden")
        self.assertEqual(self.write_count, 0)

    def test_pairing_is_an_additional_grant(self):
        store = SimpleNamespace(list_approved=lambda platform: [{"user_id": OTHER}])
        runner = SimpleNamespace(_pairing_store_for=lambda source: store)
        with mock.patch.object(self.runtime, "runner", lambda: runner):
            for op in ("profile", "memory", "skills", "set_skill"):
                self.assertEqual(self.call(op)["error"], "forbidden")
            store.list_approved = lambda platform: [{"user_id": PERSON}]
            self.assertTrue(self.call("memory")["ok"])
        folder = self.home / "platforms" / "pairing"
        folder.mkdir(parents=True)
        (folder / "mattermost-approved.json").write_text(json.dumps({OTHER: {}}))
        self.assertEqual(self.call("memory")["error"], "forbidden")
        (folder / "mattermost-approved.json").write_text("malformed")
        self.assertFalse(self.call("memory")["ok"])

    def test_memory_is_on_demand_and_is_not_in_the_summary(self):
        folder = self.home / "memories"
        folder.mkdir()
        (folder / "USER.md").write_text("Русский\n§\nSecond line\nmore\n§\nРусский")
        (folder / "MEMORY.md").write_text("secret-value")
        summary = self.call("profile")
        self.assertEqual(summary["enabled"], 2)
        self.assertEqual(summary["total"], 4)
        self.assertNotIn("Русский", str(summary))
        groups = self.call("memory")["groups"]
        self.assertEqual(groups[0]["entries"], ["Second line\nmore", "Русский"])
        self.assertEqual(groups[1]["entries"], ["***"])
        self.assertEqual(self.call("memory", {"path": "/etc/hosts"})["error"], "bad_args")
        cfg = self.runtime.config()
        cfg["memory"] = {"user_profile_enabled": False}
        self.path.write_text(json.dumps(cfg))
        self.assertEqual(self.call("memory")["groups"][0], {"id": "user", "enabled": False, "entries": []})
        for flag in (0, "false", "off"):
            cfg["memory"] = {"user_profile_enabled": flag, "memory_enabled": flag}
            self.path.write_text(json.dumps(cfg))
            self.assertTrue(all(not g["enabled"] and not g["entries"] for g in self.call("memory")["groups"]))
        cfg["memory"] = {}
        self.path.write_text(json.dumps(cfg))
        (folder / "MEMORY.md").unlink()
        (folder / "MEMORY.md").symlink_to(self.path)
        self.assertEqual(self.call("memory"), {"ok": False, "error": "unavailable"})

    def test_zero_state_and_unsupported_hosts(self):
        self.assertEqual([g["entries"] for g in self.call("memory")["groups"]], [[], []])
        self.assertFalse((self.home / "memories").exists())
        self.policy = False
        for op in ("memory", "skills"):
            self.assertEqual(self.call(op)["error"], "unavailable")

    def test_skill_catalog_has_no_path_or_body_and_protects_policy(self):
        out = self.call("skills")
        self.assertNotIn("/private", str(out))
        self.assertNotIn("RAW CODE", str(out))
        rows = {r["id"]: r for r in out["skills"]}
        self.assertTrue(rows["review"]["enabled"])
        self.assertFalse(rows["search"]["enabled"])
        self.assertEqual(rows["hermes-agent"]["locked"], "essential")
        self.assertEqual(rows["site-policy"]["locked"], "global")
        for key in ["site-policy", "hermes-agent", "/etc/passwd", "missing"]:
            self.assertFalse(self.call("set_skill", {"id": key, "enabled": True})["ok"])
        self.assertFalse(self.call("set_skill", {"id": "review", "enabled": 0})["ok"])
        self.assertFalse(self.call("set_skill", {"id": "review", "enabled": False}, expires=10)["ok"])
        self.assertEqual(self.write_count, 0)

    def test_toggles_are_persistent_idempotent_and_platform_scoped(self):
        changes = [{"id": "review", "enabled": False}, {"id": "search", "enabled": True}]
        with ThreadPoolExecutor(max_workers=2) as pool:
            result = list(pool.map(lambda x: self.call("set_skill", x), changes))
        self.assertTrue(all(r["ok"] for r in result))
        self.assertTrue(self.call("set_skill", changes[0])["ok"])
        self.assertEqual(self.write_count, 2)
        current = self.runtime.config()
        self.assertEqual(current["other"], {"preserve": 42})
        self.assertEqual(current["model"]["default"], "current")
        self.assertEqual(current["skills"], {"disabled": ["site-policy"], "platform_disabled": {
            "mattermost": ["review"], "telegram": ["review"]}})
        self.assertTrue(self.call("set_skill", {"id": "review", "enabled": True})["ok"])
        self.assertFalse(self.runtime.config()["skills"]["platform_disabled"]["mattermost"])

    def test_malformed_config_and_storage_errors_never_return_contents(self):
        with mock.patch.object(sys.modules["hermes_cli.config"], "atomic_config_replace", side_effect=ValueError("private YAML")):
            out = self.call("set_skill", {"id": "review", "enabled": False})
        self.assertEqual(out, {"ok": False, "error": "unavailable"})

    def test_current_model_survives_a_large_catalog_and_duplicate_entries(self):
        slug = "model-335"
        cfg = {"model": {"default": slug, "provider": "catalog"}}
        self.runtime.providers = lambda *_: [{"slug": "catalog", "models": ["model-1"] + [
            f"model-{i}" for i in range(350)]}]
        self.runtime.model_info = lambda *_: None
        rows = agent_models.catalog(cfg, self.home, refresh=True)[0]["models"]
        self.assertEqual(rows[0]["id"], slug)
        self.assertEqual(len({m["id"] for m in rows}), len(rows))
        self.assertEqual(len(rows), 350)
        self.assertEqual(rows[-1]["id"], "model-349")

    def test_worker_does_not_send_profile_or_error_details(self):
        from contextlib import nullcontext
        output = []
        bridge = SimpleNamespace(_scope=nullcontext, _execute=mock.Mock(side_effect=ValueError("private YAML")),
                                 home=Path("personal-name"), lock=self.lock, busy=1,
                                 stats={"failed": 0}, _post_result=lambda _, value: output.append(value))
        with self.assertLogs("relay_browser.agent_bridge", level="WARNING") as logs:
            agent_bridge.Bridge._run_call(bridge, {"kind": "agent_settings"})
        self.assertNotIn("private YAML", str(logs.output))
        self.assertNotIn("private YAML", str(output))
        self.assertNotIn("profile", output[0])
