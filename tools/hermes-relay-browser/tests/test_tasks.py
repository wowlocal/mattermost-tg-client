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

    def test_cli_session_id_is_the_default_task(self):
        # A CLI session's id rotates on compression: no task (the bot's default page).
        with mock.patch.dict(os.environ, {"HERMES_SESSION_ID": "20261203_1"}, clear=True):
            self.assertEqual(relay_browser._task(), ("", ""))

    def test_subagents_get_their_own_pages(self):
        with mock.patch.dict(os.environ, session_env("k-parent"), clear=True):
            parent, _ = relay_browser._task(None, None)
            same, _ = relay_browser._task(None, "20261203_abcdef")  # the parent's own turn id: not a child
            child1, _ = relay_browser._task(None, "sa-0-1a2b3c4d")
            child2, _ = relay_browser._task(None, "sa-1-5e6f7a8b")
            legacy, _ = relay_browser._task(None, "subagent-2-99aa00bb")
        self.assertEqual(parent, same)
        self.assertEqual(len({parent, child1, child2, legacy}), 4)

    def test_unicode_name(self):
        with mock.patch.dict(os.environ, session_env("k"), clear=True):
            task, title = relay_browser._task("билеты")
        self.assertEqual(title, "билеты")
        self.assertRegex(task, r"^[A-Za-z0-9._:-]{1,64}$")


class CommandBodyTests(unittest.TestCase):
    def setUp(self):
        relay_browser._unknown.clear()
        relay_browser._no_tasks_told.clear()
        relay_browser._named.clear()

    def run_command(self, env: dict, action: str, args: dict, view=None, caller_task_id=None):
        sent: list[dict] = []
        views = list(view) if isinstance(view, list) else None

        def fake_request(method, url, token, body=None, timeout_s=30):
            if body is not None and "action" in body:
                sent.append(body)
            if views is not None:
                return 200, (views.pop(0) if len(views) > 1 else views[0])
            return 200, view or {"id": "x", "state": "done", "result": {"ok": True, "outcome": "ok"},
                                 "client_features": ["tasks"]}

        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(relay_browser, "_request", fake_request):
            result = relay_browser._command_result(action, args, caller_task_id=caller_task_id)
        return sent, result

    def test_unconfirmed_close_does_not_schedule_a_wake_loop(self):
        view = {"id": "test", "state": "expired", "reason": "no_ack", "error": "client_unavailable"}
        with mock.patch.object(relay_browser, "_register_wake", return_value=True) as wake:
            _, result = self.run_command(session_env("cleanup"), "close", {}, view)
            self.assertEqual(result["error"], "client_unavailable")
            wake.assert_not_called()
            self.run_command(session_env("reading"), "snapshot", {}, view)
            wake.assert_called_once()

    def test_root_id_is_the_thread(self):
        env = dict(session_env("k-thread"), HERMES_SESSION_THREAD_ID="r" * 26)
        sent, _ = self.run_command(env, "snapshot", {})
        self.assertEqual(sent[0]["root_id"], "r" * 26)
        sent, _ = self.run_command(session_env("k-flat"), "snapshot", {})
        self.assertNotIn("root_id", sent[0])

    def test_returned_task_is_a_reference_not_another_name(self):
        env = session_env("tab-in-one-topic")
        opened, _ = self.run_command(env, "open", {"url": "https://app.example.org"})
        key = opened[0]["task"]
        for method, args in [("scroll", {"task": key}), ("extract", {}), ("close", {"task": key})]:
            sent, result = self.run_command(env, method, args)
            self.assertTrue(result["ok"])
            self.assertEqual(sent[0]["task"], key)
        self.assertEqual(relay_browser._named_tasks("tab-in-one-topic"), [])

    def test_returned_long_named_task_does_not_alias_another_job(self):
        env = session_env("tab-in-one-topic")
        opened, _ = self.run_command(env, "open", {"task": "the-long-name-of-the-first-job"})
        key = opened[0]["task"]
        self.assertGreater(len(key), relay_browser._TASK_NAME_MAX)
        sent, _ = self.run_command(env, "snapshot", {"task": key})
        self.assertEqual(sent[0]["task"], key)
        self.assertEqual(self.run_command(env, "snapshot", {})[1]["error"], "task_required")
        relay_browser._named.clear()
        sent, _ = self.run_command(env, "snapshot", {"task": key})
        self.assertEqual(sent[0]["task"], key)
        sent, result = self.run_command(env, "click", {"index": 1})
        self.assertEqual(sent, [])
        self.assertEqual(result["error"], "task_required")
        for other, child in [(session_env("another-topic"), None), (env, "sa-child-user"), (session_env(""), None)]:
            sent, result = self.run_command(other, "snapshot", {"task": key}, caller_task_id=child)
            self.assertEqual(sent, [])
            self.assertEqual(result["error"], "task_required")

    def test_named_jobs_require_a_name(self):
        env = session_env("k-named")
        self.run_command(env, "open", {"url": "https://a.example", "task": "flights"})
        sent, refused = self.run_command(env, "snapshot", {})
        self.assertEqual(refused["error"], "task_required")
        self.assertIn("flights", refused["detail"])
        self.assertEqual(sent, [])
        sent, ok = self.run_command(env, "snapshot", {"task": "flights"})
        self.assertTrue(ok["ok"])
        # page_text and the apps' commands never need a name; another conversation is not affected.
        self.assertTrue(self.run_command(env, "page_text", {})[1]["ok"])
        self.assertTrue(self.run_command(session_env("k-other"), "snapshot", {})[1]["ok"])

    def test_busy_is_retried_inside_the_call(self):
        busy = {"id": "x", "state": "done", "result": {"ok": False, "error": "busy", "retry_after_s": 30}}
        done = {"id": "x", "state": "done", "result": {"ok": True}, "client_features": ["tasks"]}
        with mock.patch.object(relay_browser, "BUSY_RETRY_EVERY_S", 0.05), mock.patch.object(relay_browser, "BUSY_RETRY_FOR_S", 2):
            sent, result = self.run_command(session_env("k-busy"), "open", {"url": "https://a.example"}, [busy, busy, done])
        self.assertTrue(result["ok"])
        self.assertEqual(len(sent), 3)
        self.assertEqual(len({b["id"] for b in sent}), 3)  # a new command id per try
        with mock.patch.object(relay_browser, "BUSY_RETRY_EVERY_S", 0.05), mock.patch.object(relay_browser, "BUSY_RETRY_FOR_S", 0.2):
            sent, result = self.run_command(session_env("k-busy2"), "open", {"url": "https://a.example"}, [busy])
        self.assertEqual(result["error"], "busy")
        self.assertGreaterEqual(len(sent), 2)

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
        busy = json.loads(relay_browser._format("open", {"ok": False, "error": "busy", "retry_after_s": 30}))
        self.assertIn("Tell the person", busy["guidance"])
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


class WakeTests(unittest.TestCase):
    def test_every_waiting_session_is_told(self):
        told: list[str] = []
        ctx = mock.Mock()
        ctx.inject_message.side_effect = lambda text, session_key: told.append(session_key) or True
        relay_browser._watches.clear()

        def fake_request(method, url, token, body=None, timeout_s=30):
            return 200, {"id": "wake-1"}

        with mock.patch.object(relay_browser, "_ctx", ctx), mock.patch.object(relay_browser, "_request", fake_request), \
                mock.patch.object(relay_browser, "_start_watch_thread", lambda watch: None), \
                mock.patch.object(relay_browser, "_profile_home", lambda: None):
            for key in ("thread-a", "thread-b", "thread-a"):
                with mock.patch.dict(os.environ, {"HERMES_SESSION_KEY": key}, clear=True):
                    self.assertTrue(relay_browser._register_wake(USER, CHANNEL, "https://mm", "t"))
            watch = relay_browser._watches["wake-1"]
            relay_browser._finish_watch(watch, "present")
        self.assertEqual(told, ["thread-a", "thread-b"])


class BusyReasonTests(unittest.TestCase):
    def setUp(self):
        relay_browser._named.clear()
        relay_browser._no_tasks_told.clear()

    def test_bot_limit_is_not_retried_and_says_what_to_do(self):
        busy = {"id": "x", "state": "done", "result": {"ok": False, "error": "busy", "reason": "bot_limit", "retry_after_s": 30}}
        sent = []

        def fake_request(method, url, token, body=None, timeout_s=30):
            if body is not None and "action" in body:
                sent.append(body)
            return 200, busy

        with mock.patch.dict(os.environ, session_env("k-limit"), clear=True), \
                mock.patch.object(relay_browser, "_request", fake_request), \
                mock.patch.object(relay_browser, "BUSY_RETRY_EVERY_S", 0.05), mock.patch.object(relay_browser, "BUSY_RETRY_FOR_S", 2):
            result = relay_browser._command_result("open", {"url": "https://a.example"})
        self.assertEqual(len(sent), 1)
        formatted = json.loads(relay_browser._format("open", dict(result)))
        self.assertIn("close", formatted["guidance"])
        self.assertIn("all=true", formatted["guidance"])

    def test_close_all_reaches_the_device(self):
        self.assertIn("all", relay_browser.SCHEMAS["client_browser_close"]["parameters"]["properties"])

    def test_old_app_is_told_once_per_conversation(self):
        view = {"id": "x", "state": "done", "result": {"ok": True}, "client_features": [], "task_ignored": True}

        def fake_request(method, url, token, body=None, timeout_s=30):
            return 200, view

        told = []
        for key in ("conv-a", "conv-a", "conv-b"):
            with mock.patch.dict(os.environ, session_env(key), clear=True), mock.patch.object(relay_browser, "_request", fake_request):
                told.append("tasks_note" in relay_browser._command_result("snapshot", {}))
        self.assertEqual(told, [True, False, True])
