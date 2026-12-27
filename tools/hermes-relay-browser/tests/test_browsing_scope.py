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

    def test_website_fallback_cannot_change_cloud_routing_for_other_topics(self):
        switch = {"id": "relay.cloud_browser", "value": False}
        self.assertIsNone(gate.pre_tool_call("relay_settings_set", switch))
        rb._command_result("open", {"url": "https://private.example/a"})
        no_text = json.loads(rb._format("page_text", {"ok": False, "error": "unsupported", "runs_on": "cloud"}))
        self.assertIn("client_browser_extract", no_text["guidance"])
        for setting in (switch, {"id": " relay.cloud_browser ", "value": True},
                        {"id": gate.ENGINE, "value": "standard"}):
            self.assertEqual(gate.pre_tool_call("relay_settings_set", setting)["action"], "block")
            envelope = {"calls": [{"name": "relay_settings_set", "arguments": json.dumps(setting)}]}
            self.assertEqual(gate.pre_tool_call("tool_call", envelope)["action"], "block")
        self.assertIsNone(gate.pre_tool_call("relay_settings_get", switch))
        self.assertIsNone(gate.pre_tool_call("relay_settings_set", {"id": "appearance.night_mode", "value": True}))
        with mock.patch.dict(self.env, {"HERMES_SESSION_THREAD_ID": "independent"}):
            self.assertIsNone(gate.pre_tool_call("relay_settings_set", switch))
        self.env["HERMES_SESSION_MESSAGE_ID"] = "resume"
        self.assertEqual(gate.pre_tool_call("relay_settings_set", switch)["action"], "block")
        rb._command_result("close", {})
        self.assertEqual(gate.pre_tool_call("relay_settings_set", switch)["action"], "block")
        self.env["HERMES_SESSION_MESSAGE_ID"] = "after"
        self.assertIsNone(gate.pre_tool_call("relay_settings_set", switch))

    def test_topic_can_restore_cloud_browser_it_switched_off(self):
        on = {"id": gate.CLOUD_BROWSER, "value": True}
        def change(previous, value):
            with mock.patch.object(control, "_send", return_value={"ok": True, "previous": previous, "value": value}):
                control.relay_settings_set({"id": gate.CLOUD_BROWSER, "value": value})

        change(True, False)
        rb._command_result("open", {"url": "https://private.example/a"})
        self.assertIsNone(gate.pre_tool_call("relay_settings_set", on))
        envelope = {"calls": [{"name": "relay_settings_set", "arguments": json.dumps(on)}]}
        self.assertIsNone(gate.pre_tool_call("tool_call", envelope))
        for other in ({"id": gate.CLOUD_BROWSER, "value": False}, {"id": gate.ENGINE, "value": "standard"}):
            self.assertEqual(gate.pre_tool_call("relay_settings_set", other)["action"], "block")
        envelope["calls"].append({"name": "relay_settings_set", "arguments": {"id": gate.ENGINE, "value": "standard"}})
        self.assertEqual(gate.pre_tool_call("tool_call", envelope)["action"], "block")
        change(False, True)
        self.assertEqual(gate.pre_tool_call("relay_settings_set", on)["action"], "block")
        # Off again by someone else: the topic's own change is over once it sees the setting unchanged.
        change(True, False)
        with mock.patch.object(control, "_send", return_value={"ok": True, "unchanged": True, "value": False}):
            control.relay_settings_set({"id": gate.CLOUD_BROWSER, "value": False})
        self.assertEqual(gate.pre_tool_call("relay_settings_set", on)["action"], "block")
        change(True, False)
        with mock.patch.object(gate, "RESTORE_FOR_S", 0):
            self.assertEqual(gate.pre_tool_call("relay_settings_set", on)["action"], "block")
        # The person had it off: this topic may not turn it on.
        change(False, False)
        self.assertEqual(gate.pre_tool_call("relay_settings_set", on)["action"], "block")

    def test_missing_permission_allows_one_ordinary_open(self):
        url = "https://private.example/a"
        def sent(action, args):
            rb._command_result(action, args)
            return "cloud_only" in rb._run_v2.call_args.args[2]

        self.answers = {"ok": False, "error": "cloud_only_unavailable", "cloud_reason": "permission_required"}
        self.assertTrue(sent("open", {"url": url, "cloud_only": True}))
        self.answers = {"ok": True, "runs_on": "cloud"}
        self.assertFalse(sent("open", {"url": url}))
        self.assertTrue(sent("open", {"url": url}))
        self.assertTrue(sent("snapshot", {}))
        # Another task and another refusal reason get no such open.
        self.answers = {"ok": False, "error": "cloud_only_unavailable", "cloud_reason": "permission_required"}
        self.assertTrue(sent("open", {"url": url, "cloud_only": True}))
        self.answers = {"ok": False, "error": "cloud_only_unavailable", "cloud_reason": "cloud_unavailable"}
        self.assertTrue(sent("snapshot", {}))
        self.assertTrue(sent("open", {"url": url}))
        text = json.loads(rb._format("open", {"ok": False, "error": "cloud_only_unavailable",
                                               "cloud_reason": "permission_required"}))["guidance"]
        self.assertIn("without cloud_only", text)
        # Nobody has the page and no message will come: the agent looks once instead of waiting.
        text = json.loads(rb._format("take_back", {"ok": False, "error": "person_in_control"}))["guidance"]
        self.assertIn("client_browser_snapshot once", text)
        self.assertNotIn("a message comes", text)

    def test_routing_after_reload_only_trusts_correlated_open_and_close(self):
        def event(key, tool):
            args = {"url": "https://private.example/a"} if tool == "open" else {}
            entry = {"name": "client_browser_" + tool, "arguments": json.dumps(args)}
            return {"role": "assistant", "tool_calls": [{"id": key, "function": {
                "name": "tool_call", "arguments": json.dumps({"calls": [entry]})}}]}

        def reply(key, ok, task=None):
            data = {"ok": ok, "runs_on": "cloud", "task": task}
            return {"role": "tool", "tool_call_id": key, "name": "tool_call", "content": json.dumps(data)}

        switch = {"id": "relay.cloud_browser", "value": False}
        def challenge(ident):
            handover = {"ok": False, "error": "needs_person", "handover_kind": "passkey",
                        "handover_id": ident, "runs_on": "cloud", "cloud_only": True}
            return {"role": "tool", "tool_call_id": "start", "content": json.dumps(handover)}

        start = [event("start", "open"), reply("start", True)]
        closed = start + [event("end", "close")]
        for history, blocked in ((start[:1] + [challenge("verified-credential-wait")], True),
                                 (start[:1] + [challenge("")], False),
                                 (start, True), (start[:1], False), (start[:1] + [reply("other", True)], False),
                                 (start[:1] + [reply("start", False)], False), (closed, True),
                                 (closed + [reply("end", False)], True),
                                 (closed + [reply("end", True, "other")], True),
                                 (closed + [reply("end", True)], False)):
            with self.subTest(history=history):
                gate.on_stopped(session_key=self.env["HERMES_SESSION_KEY"])
                self.env["HERMES_SESSION_MESSAGE_ID"] = "resume"
                gate.on_turn(conversation_history=history)
                self.assertEqual(bool(gate.pre_tool_call("relay_settings_set", switch)), blocked)
                with mock.patch.dict(self.env, {"HERMES_SESSION_THREAD_ID": "topic-b"}):
                    self.assertIsNone(gate.pre_tool_call("relay_settings_set", switch))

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
        self.assertIn("it makes a new attempt", result["guidance"])
        self.assertNotIn("where", result)
        self.assertIn("cloud_only", rb.SCHEMAS["client_browser_open"]["parameters"]["properties"])
