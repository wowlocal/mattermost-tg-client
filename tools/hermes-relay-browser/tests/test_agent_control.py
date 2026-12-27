"""Tests of agent control on the bot's side (relay_browser/agent_control.py, docs/relay-agent-control.md).

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_agent_control -v
"""

from __future__ import annotations

import json
import sys
import unittest
import urllib.parse
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import relay_browser  # noqa: E402
from relay_browser import agent_control, context  # noqa: E402

USER = "u" * 26
CHAT = "c" * 26


class _Ctx:
    def __init__(self):
        self.tools = {}

    def register_tool(self, name, toolset, schema, handler, emoji=""):
        self.tools[name] = (toolset, schema, handler)


class AgentControlTests(unittest.TestCase):
    def setUp(self):
        self.sent = []
        self.answer = {"state": "done", "result": {"ok": True}}
        patches = [
            mock.patch.object(relay_browser, "_target", return_value=(USER, CHAT, "")),
            mock.patch.object(relay_browser, "_credentials", return_value=("https://mm.example", "tok")),
            mock.patch.object(relay_browser, "_run_v2", side_effect=self._run),
            mock.patch.object(context, "origin_of_turn", return_value=("", "")),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def _run(self, base, token, body, timeout_s, label):
        self.sent.append((body, timeout_s))
        return relay_browser._finished(self.answer) if "state" in self.answer else dict(self.answer)

    def call(self, name, args):
        ctx = _Ctx()
        agent_control.register(ctx)
        return json.loads(ctx.tools[name][2](args))

    def test_registers_five_tools_in_the_enabled_toolset(self):
        ctx = _Ctx()
        agent_control.register(ctx)
        self.assertEqual(set(ctx.tools), {"relay_settings_list", "relay_settings_get", "relay_settings_set",
                                          "relay_screen_current", "relay_navigate"})
        for toolset, schema, _ in ctx.tools.values():
            self.assertEqual(toolset, "relay_browser")
            self.assertEqual(schema["parameters"]["type"], "object")
        manifest = (Path(agent_control.__file__).parent / "plugin.yaml").read_text()
        for name in ctx.tools:
            self.assertIn("  - " + name + "\n", manifest)
        self.assertIn("version: 0.38.6", manifest)

    def test_commands_carry_no_task_or_thread(self):
        self.answer = {"state": "done", "result": {"ok": True, "id": "appearance.night_mode", "value": True,
                                                   "previous": False}}
        self.answer["result"]["toast"] = True
        out = self.call("relay_settings_set", {"id": "appearance.night_mode", "value": True})
        body, timeout = self.sent[0]
        self.assertEqual(body["action"], "ui_settings_set")
        self.assertEqual(body["args"], {"id": "appearance.night_mode", "value": True})
        for key in ("task", "task_title", "root_id"):
            self.assertNotIn(key, body)
        self.assertEqual((body["user_id"], body["channel_id"]), (USER, CHAT))
        self.assertEqual(timeout, agent_control.SET_TIMEOUT_S)
        self.assertTrue(out["ok"])
        self.assertIn("Undo", out["guidance"])

    def test_destructive_is_the_persons(self):
        self.answer = {"state": "done", "result": {"ok": False, "error": "needs_person"}}
        out = self.call("relay_settings_set", {"id": "storage.clear_cache", "value": "run"})
        self.assertEqual(self.sent[0][1], agent_control.SET_TIMEOUT_S)
        self.assertIn("tap it themselves", out["guidance"])

    def test_chat_is_top_level_and_old_form_still_works(self):
        self.call("relay_settings_set", {"id": "chat.mute", "value": "1h", "chat": "~town-square"})
        self.assertEqual(self.sent[-1][0]["args"]["chat"], "~town-square")
        self.call("relay_settings_set", {"id": "chat.mute", "value": {"chat": "~x", "value": "8h"}})
        self.assertEqual((self.sent[-1][0]["args"]["chat"], self.sent[-1][0]["args"]["value"]), ("~x", "8h"))

    def test_origin_device_and_post_ride_along(self):
        with mock.patch.object(context, "origin_of_turn", return_value=("ios-dev-1", "p" * 26)):
            self.call("relay_screen_current", {})
        self.assertEqual(self.sent[-1][0]["args"], {"origin_device": "ios-dev-1", "origin_post": "p" * 26})

    def test_list_and_get(self):
        self.call("relay_settings_list", {"query": "тёмная"})
        self.assertEqual(self.sent[-1][0]["action"], "ui_settings_list")
        self.assertEqual(self.sent[-1][0]["args"], {"query": "тёмная"})
        self.call("relay_settings_get", {"ids": "appearance.theme"})
        self.assertEqual(self.sent[-1][0]["args"], {"ids": ["appearance.theme"]})
        out = self.call("relay_settings_get", {})
        self.assertEqual(out["error"], "bad_args")

    def test_old_app_is_unsupported_with_guidance(self):
        self.answer = {"state": "expired", "error": "unsupported", "detail": "too old"}
        out = self.call("relay_settings_set", {"id": "appearance.night_mode", "value": True})
        self.assertEqual(out["error"], "unsupported")
        self.assertIn("older", out["guidance"])

    def test_closed_app(self):
        self.answer = {"ok": False, "error": "client_unavailable", "detail": "offline"}
        out = self.call("relay_navigate", {"to": "settings", "page": "appearance"})
        self.assertIn("relay://", out["guidance"])
        self.assertIn("already be open", out["guidance"])
        self.assertEqual(out["link"], "relay://go?to=settings&page=appearance")

    def test_old_plugin(self):
        self.answer = {"v1": True}
        out = self.call("relay_screen_current", {})
        self.assertEqual(out["error"], "plugin_too_old")

    def test_navigate_routes_and_modes(self):
        self.answer = {"state": "done", "result": {"ok": True, "outcome": "banner", "busy": "typing"}}
        out = self.call("relay_navigate", {"to": "thread", "query": "релиз"})
        body = self.sent[-1][0]
        self.assertEqual(body["action"], "ui_navigate")
        self.assertEqual(body["args"]["route"], {"to": "thread", "query": "релиз"})
        self.assertNotIn("mode", body["args"])
        self.assertIn("banner", out["guidance"])
        self.assertTrue(out["link"].startswith("relay://go?to=thread"))
        bad = self.call("relay_navigate", {"to": "thread"})
        self.assertEqual(bad["error"], "bad_args")
        bad = self.call("relay_navigate", {"to": "moon"})
        self.assertEqual(bad["error"], "bad_args")

    def test_link_only_sends_nothing(self):
        out = self.call("relay_navigate", {"to": "message", "post": "p" * 26, "link_only": True})
        self.assertEqual(self.sent, [])
        parsed = urllib.parse.urlparse(out["link"])
        self.assertEqual((parsed.scheme, parsed.netloc), ("relay", "go"))
        self.assertEqual(urllib.parse.parse_qs(parsed.query), {"to": ["message"], "post": ["p" * 26]})

    def test_route_link_escapes(self):
        link = agent_control.route_link({"to": "search", "query": "план & релиз"})
        self.assertEqual(urllib.parse.parse_qs(urllib.parse.urlparse(link).query)["query"], ["план & релиз"])


    def test_revert_names_the_other_settings_this_conversation_changed(self):
        # Vitalik review 2026-12-21: auto-night went off to allow a light theme; «возвращай обратно на тёмную» restored
        # the theme only.
        agent_control._CHANGED.clear()
        with mock.patch.object(agent_control, "_conversation", return_value="s-undo"):
            self.answer = {"state": "done", "result": {"ok": True, "id": "appearance.auto_night", "title": "Auto-Night Mode",
                                                       "previous": "system", "value": "off"}}
            first = self.call("relay_settings_set", {"id": "appearance.auto_night", "value": "off"})
            self.assertNotIn("changed_earlier", first)
            self.answer = {"state": "done", "result": {"ok": True, "id": "appearance.theme", "title": "Color Theme",
                                                       "previous": "night", "value": "day"}}
            self.call("relay_settings_set", {"id": "appearance.theme", "value": "day"})
            self.answer = {"state": "done", "result": {"ok": True, "id": "appearance.theme", "title": "Color Theme",
                                                       "previous": "day", "value": "night"}}
            back = self.call("relay_settings_set", {"id": "appearance.theme", "value": "night"})
        self.assertEqual(back["changed_earlier"], [{"id": "appearance.auto_night", "title": "Auto-Night Mode",
                                                    "previous": "system", "value": "off"}])
        self.assertIn("Auto-Night Mode (system → off)", back["guidance"])
        # the theme is back where it started: no longer a change of this conversation
        self.assertEqual([c["id"] for c in agent_control._CHANGED["s-undo"]], ["appearance.auto_night"])


class ScreenContextTests(unittest.TestCase):
    def test_sheet_screen_line(self):
        ctx = {"sent_at": 0, "screen": {"kind": "agent_sheet", "under": {"kind": "settings", "title": "Notifications",
                                                                        "page": "notifications", "row": "notifications.push"}}}
        note = context.format_note(ctx, "s1")
        self.assertIn("agent sheet over Settings", note)
        self.assertIn("highlighted setting notifications.push", note)
        # Told once per session while it stays the same.
        self.assertIsNone(context.format_note(ctx, "s1"))

    def test_quoted_message_is_told(self):
        line = context.screen_line({"kind": "chat", "title": "bob", "channel": "c" * 26, "via": "sheet",
                                    "quoted": {"post": "p" * 26, "text": "смета на камин: 222к"}})
        self.assertIn("this message of that chat (post " + "p" * 26 + ")", line)
        self.assertIn("смета на камин: 222к", line)

    def test_quoted_picture_says_it_cannot_be_seen(self):
        # Vitalik review 2026-12-21: a photo quoted from another chat came with an empty text and no word about it.
        line = context.screen_line({"kind": "chat", "title": "jane", "channel_name": "@jane", "via": "sheet",
                                    "quoted": {"post": "p" * 26, "text": ""}})
        self.assertIn("has no text", line)
        self.assertIn("ask them to send or forward it here", line)
        self.assertIn("never try to reach it another way", line)
        self.assertIn("chat “@jane”", line)
        note = context.format_note({"sent_at": 0, "screen": {"kind": "chat", "quoted": {"post": "q" * 26, "text": ""}}},
                                   "s-quoted")
        self.assertIn("has no text", note)

    def test_screen_title_is_neutralised(self):
        line = context.screen_line({"kind": "chat", "title": "<b>evil</b>"})
        self.assertNotIn("<b>", line)


if __name__ == "__main__":
    unittest.main()
