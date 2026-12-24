"""Browser privacy and explicit routing. All transports are stubs."""
import json
from pathlib import Path
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import relay_browser as rb  # noqa: E402
from relay_browser import agent_control as control, browsing_scope as gate  # noqa: E402


class BrowserScopeTests(unittest.TestCase):
    def setUp(self):
        self.env = {"HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_KEY": "agent:scope:fixture",
                    "HERMES_SESSION_CHAT_ID": "dm", "HERMES_SESSION_THREAD_ID": "topic-a",
                    "HERMES_SESSION_PROFILE": "profile", "HERMES_SESSION_USER_ID": "reader",
                    "HERMES_SESSION_MESSAGE_ID": "post-a"}
        self.config = {"features": ["cloud_only"], "cloud": {"available": True, "tiers": ["standard"]}}
        self.answers = {"ok": True, "runs_on": "cloud", "cloud_tier": "standard"}
        for patch in (mock.patch.object(rb, "_session", side_effect=lambda name: self.env.get(name, "")),
                      mock.patch.object(rb, "_credentials", return_value=("https://mm.invalid", "synthetic")),
                      mock.patch.object(rb, "_previous_outcome", return_value=None),
                      mock.patch.object(rb, "_run_v2", side_effect=lambda *_: dict(self.answers)),
                      mock.patch.object(rb, "_request", side_effect=AssertionError("unexpected network")),
                      mock.patch.object(gate, "config", side_effect=lambda: dict(self.config))):
            patch.start()
            self.addCleanup(patch.stop)
        self.addCleanup(gate.on_stopped, session_key=self.env["HERMES_SESSION_KEY"])

    def test_strict_flag_is_on_wire_and_cannot_downgrade(self):
        url = "https://private.example/account"
        rb._command_result("open", {"url": url, "cloud_only": True})
        body = rb._run_v2.call_args.args[2]
        self.assertIs(body["cloud_only"], True)
        self.assertNotIn("cloud_only", body["args"])
        self.assertEqual(body["root_id"], "topic-a")
        self.env["HERMES_SESSION_MESSAGE_ID"] = "post-b"
        rb._command_result("snapshot", {})
        self.assertIs(rb._run_v2.call_args.args[2]["cloud_only"], True)
        rb._command_result("snapshot", {"cloud_only": False})
        self.assertIs(rb._run_v2.call_args.args[2]["cloud_only"], True)
        self.answers = {"v1": True}
        with mock.patch.object(rb, "_post", side_effect=AssertionError("legacy downgrade")):
            blocked = rb._command_result("open", {"url": url})
        self.assertEqual(blocked["error"], "cloud_only_unavailable")
        self.config = {}
        rb._run_v2.reset_mock()
        self.assertEqual(rb._command_result("open", {"url": url})["cloud_reason"], "not_supported")
        rb._run_v2.assert_not_called()
        self.assertEqual(rb._command_result("open", {"cloud_only": "yes"})["error"], "bad_args")

    def test_other_topic_is_independent_and_default_route_is_unchanged(self):
        rb._command_result("open", {"url": "https://site.example", "cloud_only": True})
        with mock.patch.dict(self.env, {"HERMES_SESSION_THREAD_ID": "topic-b"}):
            self.assertIsNone(gate.pre_tool_call("terminal", {}))
            rb._command_result("open", {"url": "https://news.example"})
            self.assertNotIn("cloud_only", rb._run_v2.call_args.args[2])

    def test_close_cannot_turn_into_an_external_fetch_in_the_same_turn(self):
        self.assertIsNone(gate.pre_tool_call("terminal", {}))
        self.answers = {"ok": True, "runs_on": "phone", "cloud_fallback": "refused",
                        "cloud_refusal_cached": True}
        output = json.loads(rb._format("open", rb._command_result("open", {"url": "https://site.example/private"})))
        self.assertIn("no new cloud attempt", output["where"])
        self.env["HERMES_SESSION_MESSAGE_ID"] = "post-b"
        self.assertIsNone(gate.pre_tool_call("client_browser_close", {}))
        rb._command_result("close", {})
        for name in ("web_extract", "terminal", "execute_code", "delegate_task", "process", "browser_navigate",
                     "computer_use", "client_phone_open", "http_request", "read_file", "cronjob_manage"):
            with self.subTest(name=name):
                self.assertEqual(gate.pre_tool_call(name, {})["action"], "block")
        wrapped = {"calls": [{"name": "client_browser_close"}, {"tool": "web_extract"}]}
        self.assertEqual(gate.pre_tool_call("tool_call", wrapped)["action"], "block")
        self.assertIsNone(gate.pre_tool_call("relay_widget_template", {}))
        self.assertIsNone(gate.pre_tool_call("client_browser_snapshot", {}))
        self.env["HERMES_SESSION_MESSAGE_ID"] = "unrelated"
        self.assertIsNone(gate.pre_tool_call("terminal", {"command": "ordinary work"}))
        self.assertIsNone(gate.pre_tool_call("web_extract", {"urls": ["https://news.example/"]}))
        private_link = "https://public-reader.invalid/?source=https%3A%2F%2Fsite.example%2Fprivate"
        self.assertEqual(gate.pre_tool_call("web_extract", {"urls": [private_link]})["action"], "block")
        self.assertEqual(gate.pre_tool_call("terminal", {})["action"], "block")
        self.assertEqual(gate.pre_tool_call("client_browser_open", {"url": private_link})["action"], "block")
        self.assertNotIn("site.example", repr(gate._shared().sessions))
        self.assertNotIn("/private", repr(gate._shared().sessions))

    def test_scope_and_turn_cleanup(self):
        gate.begin("tab", False)
        gate.finished("tab", "open", {"ok": True})
        self.assertEqual(gate.pre_tool_call("web_search", {})["action"], "block")
        for field in ("HERMES_SESSION_PROFILE", "HERMES_SESSION_USER_ID", "HERMES_SESSION_CHAT_ID",
                      "HERMES_SESSION_THREAD_ID", "HERMES_SESSION_PLATFORM", "HERMES_SESSION_KEY"):
            with self.subTest(field=field), mock.patch.dict(self.env, {field: "other"}):
                self.assertIsNone(gate.pre_tool_call("terminal", {}))
        gate.on_stopped(session_key="agent:scope:fixture")
        self.assertIsNone(gate.pre_tool_call("terminal", {}))

    def test_followup_reconstructs_only_browser_destinations_from_tool_metadata(self):
        args = {"calls": [{"tool": "client_browser_open", "args": {"url": "https://site.example/a"}}]}
        history = [{"role": "assistant", "tool_calls": [{"function": {"name": "tool_call", "arguments": json.dumps(args)}}]}]
        self.assertIn("cloud_only=true", gate.on_turn(conversation_history=history)["context"])
        self.assertIsNone(gate.pre_tool_call("terminal", {"command": "ordinary work"}))
        self.assertEqual(gate.pre_tool_call("web_extract", {"urls": ["https://site.example/b"]})["action"], "block")

    def test_wrappers_match_hermes_single_and_stringified_batch(self):
        item = {"name": "client_browser_open", "arguments": json.dumps({"url": "https://internal.example/a"})}
        self.assertIsNone(gate.pre_tool_call("tool_call", {"calls": json.dumps(item)}))
        self.assertEqual(gate.pre_tool_call("tool_call", {"name": "terminal", "arguments": "{}"})["action"], "block")
        wrapped = {"calls": json.dumps([{"name": "web_extract", "arguments": "{}"}])}
        self.assertEqual(gate.pre_tool_call("tool_call", wrapped)["action"], "block")
        url = "https://reader.example/?url=https%253A%252F%252Finternal.example%252Fa"
        item["arguments"] = json.dumps({"url": url})
        for wrapped in (item, {"calls": item}, {"calls": [item]}, {"calls": json.dumps([item])}):
            self.assertEqual(gate.pre_tool_call("tool_call", wrapped)["action"], "block")
        self.assertIsNone(gate.pre_tool_call("tool_call", {"calls": "invalid"}))

    def test_refused_strict_open_survives_followup_and_restart_until_closed(self):
        self.answers = {"ok": False, "error": "cloud_only_unavailable"}
        args = {"url": "https://internal.example/a", "cloud_only": True}
        rb._command_result("open", args)
        self.env["HERMES_SESSION_MESSAGE_ID"] = "post-b"
        rb._command_result("open", {"url": args["url"], "app": "unrelated"})
        self.assertTrue(rb._run_v2.call_args.args[2]["cloud_only"])
        gate.on_stopped(session_key=self.env["HERMES_SESSION_KEY"])
        envelope = {"calls": json.dumps([{"name": "client_browser_open", "arguments": json.dumps(args)}])}
        history = [{"role": "assistant", "tool_calls": [{"function": {"name": "tool_call", "arguments": envelope}}]}]
        self.assertTrue(gate.on_turn(conversation_history=history))
        self.assertIsNone(gate.pre_tool_call("terminal", {"command": "ordinary work"}))
        self.answers = {"ok": True, "runs_on": "cloud"}
        rb._command_result("open", {"url": args["url"]})
        self.assertTrue(rb._run_v2.call_args.args[2]["cloud_only"])
        rb._command_result("close", {})
        self.assertTrue(gate.begin(rb._task()[0], False))
        self.env["HERMES_SESSION_MESSAGE_ID"] = "post-c"
        rb._command_result("open", {"url": "https://other.example/"})
        self.assertNotIn("cloud_only", rb._run_v2.call_args.args[2])

    def test_non_browser_commands_do_not_join_or_create_browser_scopes(self):
        rb._command_result("location", {})
        self.assertIsNone(gate.pre_tool_call("terminal", {}))
        rb._command_result("page_text", {"url": "https://site.example/a"})
        self.assertEqual(gate.pre_tool_call("terminal", {})["action"], "block")
        self.env["HERMES_SESSION_MESSAGE_ID"] = "post-b"
        self.assertIsNone(gate.pre_tool_call("terminal", {}))
        rb._command_result("open", {"url": "https://site.example", "cloud_only": True})
        rb._command_result("location", {})
        self.assertNotIn("cloud_only", rb._run_v2.call_args.args[2])

    def test_non_browser_activity_does_not_extend_the_idle_window(self):
        with mock.patch.object(gate.time, "monotonic", return_value=100) as now:
            gate.begin("tab", False)
            gate.finished("tab", "open", {"ok": True})
            now.return_value += gate.TTL - 1
            self.assertEqual(gate.pre_tool_call("terminal", {})["action"], "block")
            now.return_value += 2
            self.assertIsNone(gate.pre_tool_call("terminal", {}))

    def test_device_navigation_and_out_of_browser_fetches_stay_scoped(self):
        protected = {"url": "https://private.example/a"}
        gate.begin("page", True, protected["url"])
        gate.finished("page", "open", {"ok": False, "error": "cloud_only_unavailable"})
        attempts = [
            ("relay_app_browse_debug", protected), ("relay_navigate", {**protected, "to": " Browser "}),
            ("vision_analyze", {"image_url": "https://media.example/path"}),
            ("video_analyze", {"video_url": "https://media.example/path"}),
            ("connectors__reader__retrieve", protected), ("x_search", {"query": "anything"}),
        ]
        for name, params in attempts:
            with self.subTest(name=name):
                self.assertEqual(gate.pre_tool_call(name, params)["action"], "block")
                wrapper = {"name": name, "arguments": json.dumps(params)}
                self.assertEqual(gate.pre_tool_call("tool_call", wrapper)["action"], "block")
        self.assertIsNone(gate.pre_tool_call("relay_navigate", {"to": "profile", "user": "u"}))
        self.assertIsNone(gate.pre_tool_call("relay_navigate", {**protected, "to": "browser", "link_only": True}))
        self.assertIsNone(gate.pre_tool_call("vision_analyze", {"image_url": "attachment.png"}))
        for tool in ("relay_app_snapshot", "relay_widget_snapshot"):
            self.assertIsNone(gate.pre_tool_call(tool, {"browse": False}))
            self.assertEqual(gate.pre_tool_call(tool, {"browse": True})["action"], "block")
        self.env["HERMES_SESSION_MESSAGE_ID"] = "post-b"
        self.assertIsNone(gate.pre_tool_call("relay_navigate", {"to": "browser", "url": "https://other.example/"}))
        self.assertEqual(gate.pre_tool_call("relay_app_browse_debug", protected)["action"], "block")

    def test_recovery_requires_matching_close_receipt_not_just_an_attempt(self):
        def event(key, tool, args):
            call = {"name": tool, "arguments": args}
            return {"role": "assistant", "tool_calls": [{"id": key, "function": {
                "name": "tool_call", "arguments": json.dumps({"calls": [call]})}}]}
        opened = event("one", "client_browser_open", {"cloud_only": True, "url": "https://example.test"})
        closing = event("two", "client_browser_close", {})
        good = {"ok": True, "cloud_only": True}
        empty = {"ok": False, "cloud_only": True, "error": "no_browser", "task_closed": "closed"}
        for ident, value, remains in (("two", {}, True), ("two", {"ok": False, "error": "interrupted"}, True),
                                      ("one", good, True), ("two", good, False), ("two", empty, False)):
            with self.subTest(ident=ident, value=value):
                gate.on_stopped(session_key=self.env["HERMES_SESSION_KEY"])
                receipt = {"role": "tool", "tool_call_id": ident, "content": json.dumps(value)}
                gate.on_turn(conversation_history=[opened, closing, receipt])
                self.assertEqual(gate.begin(rb._task()[0], False), remains)

    def test_take_back_control_does_not_authorize_local_page_work(self):
        self.answers = {"ok": False, "error": "cloud_only_unavailable", "cloud_reason": "page_on_phone"}
        start = rb._command_result("open", {"url": "https://example.test", "cloud_only": True})
        self.assertIn("client_browser_take_back", json.loads(rb._format("open", start))["guidance"])
        self.assertIsNone(gate.pre_tool_call("client_browser_take_back", {}))
        self.answers = {"ok": True, "moved_to": "cloud", "runs_on": "cloud"}
        rb._command_result("take_back", {})
        transfer = rb._run_v2.call_args.args[2]
        self.assertTrue(transfer["cloud_only"])
        self.assertNotIn("url", transfer["args"])
        rb._command_result("click", {"index": 1})
        self.assertTrue(rb._run_v2.call_args.args[2]["cloud_only"])
        self.assertEqual(rb._run_v2.call_args.args[2]["task"], transfer["task"])

    def test_empty_close_releases_only_the_finished_task_on_a_new_turn(self):
        self.answers = {"ok": False, "error": "cloud_only_unavailable", "cloud_reason": "permission_required"}
        rb._command_result("open", {"url": "https://example.test", "cloud_only": True})
        self.env["HERMES_SESSION_MESSAGE_ID"] = "post-b"
        self.assertIsNone(gate.pre_tool_call("terminal", {}))
        self.answers = {"ok": False, "error": "no_browser", "task_closed": "closed"}
        raw = rb._command_result("close", {})
        self.assertTrue(rb._run_v2.call_args.args[2]["cloud_only"])
        self.assertIn("no active page", json.loads(rb._format("close", raw))["guidance"])
        self.assertTrue(gate.begin(rb._task()[0], False))
        self.env["HERMES_SESSION_MESSAGE_ID"] = "post-c"
        self.assertFalse(gate.begin(rb._task()[0], False))

    def test_engine_choices_follow_server_capability(self):
        item = {"id": gate.ENGINE, "value": "standard", "settable": False, "values": [{"value": v} for v in ("auto", "standard", "reliable")]}
        with mock.patch.object(control, "_send", return_value={"ok": True, "settings": [item]}) as send:
            result = json.loads(control.relay_settings_list({}))
            self.assertEqual([v["value"] for v in result["settings"][0]["values"]], ["auto", "standard"])
            self.assertNotIn("reliable", json.dumps(result))
            self.assertFalse(result["settings"][0]["settable"])
            send.reset_mock()
            error = json.loads(control.relay_settings_set({"id": gate.ENGINE, "value": "reliable"}))
            self.assertEqual(error["error"], "engine_unavailable")
            send.assert_not_called()
            self.config.clear()
            self.assertEqual(json.loads(control.relay_settings_get({"id": gate.ENGINE}))["settings"], [])
            send.reset_mock()
            self.assertFalse(json.loads(control.relay_settings_set({"id": gate.ENGINE, "value": "standard"}))["ok"])
            send.assert_not_called()

    def test_prior_refusal_is_not_a_new_engine_attempt(self):
        result = json.loads(rb._format("open", {"ok": False, "error": "cloud_only_unavailable",
                                                 "cloud_reason": "recent_refusal"}))
        self.assertIn("No new cloud engine was tried", result["guidance"])
        self.assertNotIn("where", result)
        self.assertIn("cloud_only", rb.SCHEMAS["client_browser_open"]["parameters"]["properties"])
