"""Tests of parallel tasks in the relay_browser tools (docs/relay-agent-tasks.md, "Hermes").

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest discover -s tests -v
Hermes is never imported: the session's variables come from the process environment (the plugin's fallback), and the
HTTP layer is a fake.
"""

from __future__ import annotations

import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import relay_browser  # noqa: E402
from relay_browser import context  # noqa: E402

USER = "u" * 26
CHANNEL = "c" * 26


def session_env(key: str | None = None, session_id: str | None = None) -> dict:
    env = {"HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_ACTOR_ID": USER, "HERMES_SESSION_CHAT_ID": CHANNEL,
           "MATTERMOST_URL": "https://mm.example", "MATTERMOST_TOKEN": "t"}
    if key:
        env["HERMES_SESSION_KEY"] = key
    if session_id:
        env["HERMES_SESSION_ID"] = session_id
    return env


class TaskIdTests(unittest.TestCase):
    def test_two_threads_get_two_tasks(self):
        with mock.patch.dict(os.environ, session_env("agent:main:mattermost:dm:" + CHANNEL + ":rootA"), clear=True):
            a, title_a = relay_browser._task()
        with mock.patch.dict(os.environ, session_env("agent:main:mattermost:dm:" + CHANNEL + ":rootB"), clear=True):
            b, _ = relay_browser._task()
        self.assertTrue(a.startswith("s.") and b.startswith("s."))
        self.assertNotEqual(a, b)
        self.assertEqual(title_a, "")

    def test_same_conversation_same_task(self):
        env = session_env("agent:main:mattermost:dm:" + CHANNEL)
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertEqual(relay_browser._task(), relay_browser._task())

    def test_session_key_is_not_sent_in_clear(self):
        key = "agent:main:mattermost:dm:" + CHANNEL + ":root"
        with mock.patch.dict(os.environ, session_env(key), clear=True):
            task, _ = relay_browser._task()
        self.assertNotIn(CHANNEL, task)
        self.assertLessEqual(len(task), 64)

    def test_explicit_name_is_scoped_and_titled(self):
        with mock.patch.dict(os.environ, session_env("k1"), clear=True):
            base, _ = relay_browser._task()
            flights, title = relay_browser._task("  Flights   to Lisbon ")
            hotels, _ = relay_browser._task("hotels")
        with mock.patch.dict(os.environ, session_env("k2"), clear=True):
            other_flights, _ = relay_browser._task("Flights to Lisbon")
        self.assertEqual(title, "Flights to Lisbon")
        self.assertTrue(flights.startswith(base + "."))
        self.assertNotEqual(flights, hotels)
        self.assertNotEqual(flights, other_flights)
        self.assertRegex(flights, r"^[A-Za-z0-9._:-]{1,64}$")

    def test_no_session_is_the_default_task(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(relay_browser._task(), ("", ""))

    def test_cli_session_id(self):
        with mock.patch.dict(os.environ, {"HERMES_SESSION_ID": "20261203_1"}, clear=True):
            task, _ = relay_browser._task()
        self.assertTrue(task.startswith("s."))

    def test_unicode_name(self):
        with mock.patch.dict(os.environ, session_env("k"), clear=True):
            task, title = relay_browser._task("билеты")
        self.assertEqual(title, "билеты")
        self.assertRegex(task, r"^[A-Za-z0-9._:-]{1,64}$")


class CommandBodyTests(unittest.TestCase):
    def setUp(self):
        relay_browser._unknown.clear()
        relay_browser._no_tasks_told.clear()

    def run_command(self, env: dict, action: str, args: dict, view: dict | None = None):
        sent: list[dict] = []

        def fake_request(method, url, token, body=None, timeout_s=30):
            if body is not None and "action" in body:
                sent.append(body)
            return 200, view or {"id": "x", "state": "done", "result": {"ok": True, "outcome": "ok"},
                                 "client_features": ["tasks"]}

        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(relay_browser, "_request", fake_request):
            result = relay_browser._command_result(action, args)
        return sent, result

    def test_body_carries_task_and_title(self):
        sent, result = self.run_command(session_env("k-thread"), "open", {"url": "https://example.com", "title": "GitHub licence"})
        self.assertEqual(len(sent), 1)
        self.assertTrue(sent[0]["task"].startswith("s."))
        self.assertEqual(sent[0]["task_title"], "GitHub licence")
        self.assertNotIn("title", sent[0]["args"])
        self.assertNotIn("task", sent[0]["args"])
        self.assertTrue(result["ok"])
        self.assertNotIn("tasks_note", result)

    def test_explicit_task_wins_over_title(self):
        sent, _ = self.run_command(session_env("k"), "open", {"url": "https://example.com", "task": "flights", "title": "x"})
        self.assertEqual(sent[0]["task_title"], "flights")

    def test_no_session_sends_no_task(self):
        env = {"RELAY_BROWSER_USER_ID": USER, "RELAY_BROWSER_CHANNEL_ID": CHANNEL, "RELAY_BROWSER_MM_URL": "https://mm",
               "RELAY_BROWSER_MM_TOKEN": "t"}
        sent, _ = self.run_command(env, "snapshot", {})
        self.assertNotIn("task", sent[0])
        self.assertNotIn("task_title", sent[0])

    def test_old_device_is_told_once(self):
        view = {"id": "x", "state": "done", "result": {"ok": True}, "client_features": [], "task_ignored": True,
                "warning": "the person's Relay app runs every task in one page"}
        _, first = self.run_command(session_env("k"), "snapshot", {}, view)
        _, second = self.run_command(session_env("k"), "snapshot", {}, view)
        self.assertIn("tasks_note", first)
        self.assertNotIn("tasks_note", second)
        self.assertNotIn("warning", first)
        self.assertNotIn("client_features", first)

    def test_old_plugin_says_nothing(self):
        view = {"id": "x", "state": "done", "result": {"ok": True}}
        _, result = self.run_command(session_env("k"), "snapshot", {}, view)
        self.assertNotIn("tasks_note", result)

    def test_unknown_outcome_is_per_task(self):
        relay_browser._remember_unknown((USER, CHANNEL, "s.other"), "cmd-1", "click", "interrupted")
        with mock.patch.dict(os.environ, session_env("k"), clear=True):
            mine, _ = relay_browser._task()
        relay_browser._remember_unknown((USER, CHANNEL, mine), "cmd-2", "type", "interrupted")
        calls: list[str] = []

        def fake_request(method, url, token, body=None, timeout_s=30):
            calls.append(url)
            if "/v2/commands/cmd-" in url:
                return 200, {"state": "done", "result": {"ok": True}}
            return 200, {"id": "x", "state": "done", "result": {"ok": True}}

        with mock.patch.dict(os.environ, session_env("k"), clear=True), mock.patch.object(relay_browser, "_request", fake_request):
            result = relay_browser._command_result("snapshot", {})
        self.assertEqual(result["previous_command"]["action"], "type")
        self.assertTrue(any("cmd-2" in u for u in calls))
        self.assertFalse(any("cmd-1" in u for u in calls))
        self.assertIn((USER, CHANNEL, "s.other"), relay_browser._unknown)

    def test_guidance_for_busy_and_closed(self):
        busy = json.loads(relay_browser._format("open", {"ok": False, "error": "busy", "retry_after_s": 60}))
        self.assertIn("minute", busy["guidance"])
        closed = json.loads(relay_browser._format("snapshot", {"ok": False, "error": "no_browser", "task_closed": "evicted",
                                                              "last_url": "https://example.com/a"}))
        self.assertIn("open it again", closed["guidance"])

    def test_every_browser_tool_takes_a_task(self):
        for name, schema in relay_browser.SCHEMAS.items():
            self.assertIn("task", schema["parameters"]["properties"], name)
        self.assertIn("title", relay_browser.SCHEMAS["client_browser_open"]["parameters"]["properties"])


class ContextNoteTests(unittest.TestCase):
    def test_bot_task_is_named_and_never_the_persons(self):
        ctx = {"sent_at": 1_000_000, "page": {"url": "https://github.com/torvalds/linux", "title": "linux",
                                              "driver": "bot", "bot": "Vitalik", "task": "GitHub licence",
                                              "state": "closed", "at": 990_000},
               "recent": [{"url": "https://en.wikipedia.org/wiki/Eiffel_Tower", "title": "Eiffel Tower", "at": 980_000,
                           "driver": "bot", "bot": "Vitalik", "task": "Eiffel"},
                          {"url": "https://example.com/mine", "title": "Mine", "at": 970_000}]}
        note = context.format_note(ctx, "session-tasks-1")
        self.assertIn("Vitalik drove it for its task “GitHub licence”", note)
        self.assertIn("Vitalik drove it for “Eiffel”", note)
        self.assertNotIn("they browsed it themselves", note)


if __name__ == "__main__":
    unittest.main()
