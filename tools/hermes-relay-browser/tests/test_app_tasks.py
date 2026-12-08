"""Tests of app tasks on the bot's side (relay_browser/app_tasks.py, docs/relay-widget-tasks.md): the task session,
the brief, the turn-end rule, the update tool, the page title, and the worker's cancel.

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_app_tasks -v
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import relay_browser  # noqa: E402
from relay_browser import app_tasks, context  # noqa: E402

ROOT = "r" * 26
OTHER = "o" * 26
CHAT = "c" * 26
USER = "u" * 26
BASE = "https://mm.example"
TASK = {"id": "task-1", "app_id": "coffee", "title": "🛒 Buying coffee beans", "state": "queued",
        "url": "http://127.0.0.1:8899/", "instructions": "1. Open the beans.\n2. Check out.",
        "success": "An order confirmation with an order number", "data": {"quantity": 2}, "confirm": "before_payment",
        "root_id": ROOT, "channel_id": CHAT, "user_id": USER, "result_keys": ["order_id"]}


class FakeServer:
    """The plugin's app-task routes, as far as the bot sees them."""

    def __init__(self, task: dict | None = None):
        self.task = dict(task) if task else None
        self.calls: list[tuple] = []

    def __call__(self, method, url, token, body=None, timeout_s=0):
        self.calls.append((method, url, body))
        if "/v2/app-tasks?root_id=" in url:
            root = url.rsplit("=", 1)[1]
            if self.task and self.task["root_id"] == root:
                return 200, dict(self.task)
            return 404, {"error": "not_found"}
        if url.endswith("/update"):
            if self.task["state"] in ("done", "failed", "cancelled"):
                return 409, {"ok": False, "error": "task_ended", "state": self.task["state"]}
            if body.get("state") == "done" and "order_id" not in (body.get("result") or {}):
                return 400, {"ok": False, "error": "missing_result_keys", "missing": ["order_id"]}
            self.task.update({k: v for k, v in body.items() if k in ("state", "progress", "result", "error")})
            return 200, dict(self.task, ok=True)
        if "/v2/app-tasks/" in url and method == "GET":
            return 200, dict(self.task, page_task="s.abc")
        if "/v2/commands" in url:
            return 202, {"id": body["id"], "state": "sent"}
        return 404, {}


class Base(unittest.TestCase):
    def setUp(self):
        app_tasks._not_task.clear()
        app_tasks._tasks.clear()
        # Other modules' tests use the same thread ids: leave no task behind.
        self.addCleanup(app_tasks._tasks.clear)
        self.addCleanup(app_tasks._not_task.clear)
        self.env = {"HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_THREAD_ID": ROOT}
        self.server = FakeServer(TASK)
        patches = [
            mock.patch.object(app_tasks, "_session", lambda name: self.env.get(name, "")),
            mock.patch.object(relay_browser, "_credentials", lambda: (BASE, "token")),
            mock.patch.object(relay_browser, "_request", self.server),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)


class SessionTests(Base):
    def test_task_thread_and_negative_memory(self):
        self.assertEqual(app_tasks.current_task()["id"], "task-1")
        self.env["HERMES_SESSION_THREAD_ID"] = OTHER
        self.assertIsNone(app_tasks.current_task())
        asked = len(self.server.calls)
        self.assertIsNone(app_tasks.current_task(fresh=True))
        self.assertEqual(len(self.server.calls), asked, "a thread known to be no task is not asked again")
        # ...until the memory's time is up (a task opened on a thread that was asked about before).
        app_tasks._not_task[OTHER] -= app_tasks._NOT_TASK_TTL_S + 1
        app_tasks.current_task()
        self.assertEqual(len(self.server.calls), asked + 1)

    def test_no_thread_no_lookup(self):
        self.env["HERMES_SESSION_THREAD_ID"] = ""
        self.assertIsNone(app_tasks.current_task())
        self.assertEqual(self.server.calls, [])

    def test_page_title(self):
        self.assertEqual(app_tasks.task_title_for_session(), "🛒 Buying coffee beans")


class HookTests(Base):
    def test_first_turn_gets_the_brief(self):
        out = app_tasks.on_llm_call(is_first_turn=True)["context"]
        self.assertIn("<relay_task id=\"task-1\"", out)
        self.assertIn("1. Open the beans.", out)
        self.assertIn("do not tap it", out)
        self.assertIn("client_browser_hand_over", out)
        self.assertIn("order_id", out)

    def test_automatic_purchase_brief(self):
        self.server.task["confirm"] = "none"
        out = app_tasks.on_llm_call(is_first_turn=True)["context"]
        self.assertIn("Payment: automatic", out)
        self.assertNotIn("do not tap it", out)

    def test_later_turns_get_one_line(self):
        self.server.task.update(state="running", progress="On 127.0.0.1:8899")
        out = app_tasks.on_llm_call(is_first_turn=False)["context"]
        self.assertNotIn("Steps:", out)
        self.assertIn("running — On 127.0.0.1:8899", out)

    def test_ended_task_says_stop(self):
        self.server.task["state"] = "cancelled"
        out = app_tasks.on_llm_call(is_first_turn=True)["context"]
        self.assertIn("do not use the browser", out)
        self.assertIn("[SILENT]", out)

    def test_answer_in_topic_runs_again(self):
        self.server.task.update(state="needs_you", progress="Waiting for your answer in the topic")
        app_tasks.on_llm_call(is_first_turn=False)
        self.assertEqual(self.server.task["state"], "running")

    def test_person_on_the_page_stays_needs_you(self):
        self.server.task.update(state="needs_you", handover="ho-1")
        app_tasks.on_llm_call(is_first_turn=False)
        self.assertEqual(self.server.task["state"], "needs_you")

    def test_turn_end_while_running_needs_the_person(self):
        self.server.task["state"] = "running"
        app_tasks.on_turn_end()
        self.assertEqual(self.server.task["state"], "needs_you")
        self.assertIn("answer", self.server.task["progress"])

    def test_turn_end_after_done_changes_nothing(self):
        self.server.task["state"] = "done"
        app_tasks.on_turn_end()
        self.assertFalse(any(u.endswith("/update") for _, u, _ in self.server.calls))

    def test_no_task_no_context(self):
        self.env["HERMES_SESSION_THREAD_ID"] = OTHER
        self.assertIsNone(app_tasks.on_llm_call(is_first_turn=True))

    def test_browsing_context_skipped_in_a_task_topic(self):
        env = dict(self.env, HERMES_SESSION_CHAT_TYPE="dm", HERMES_SESSION_CHAT_ID=CHAT, HERMES_SESSION_MESSAGE_ID="m" * 26)
        with mock.patch.object(context, "_session", lambda name: env.get(name, "")):
            self.assertIsNone(context.on_llm_call(session_id="s1", platform="mattermost", is_first_turn=True))


class ToolTests(Base):
    def test_progress_and_done(self):
        out = json.loads(app_tasks.handle_update({"progress": "Added 2 bags to the cart"}))
        self.assertTrue(out["ok"])
        out = json.loads(app_tasks.handle_update({"state": "done", "result": {"total": "€9"}}))
        self.assertEqual(out["error"], "missing_result_keys")
        self.assertIn("guidance", out)
        out = json.loads(app_tasks.handle_update({"state": "done", "result": {"order_id": "A-1042"}}))
        self.assertEqual(out["state"], "done")
        self.assertIn("close the page", out["guidance"])
        out = json.loads(app_tasks.handle_update({"progress": "late"}))
        self.assertEqual(out["error"], "task_ended")

    def test_not_in_a_task(self):
        self.env["HERMES_SESSION_THREAD_ID"] = OTHER
        # A progress line outside a task is narration (docs/relay-agent-progress.md): noted, nothing sent.
        self.assertEqual(json.loads(app_tasks.handle_update({"progress": "x"})), {"ok": True, "noted": True})
        self.assertEqual(json.loads(app_tasks.handle_update({"state": "done", "result": {}}))["error"], "not_in_task")

    def test_empty_update(self):
        self.assertEqual(json.loads(app_tasks.handle_update({}))["error"], "bad_args")


class CancelTests(Base):
    def test_cancel_closes_the_page_and_tells_the_session(self):
        injected = []
        bridge = SimpleNamespace(base=BASE, token="token", _request=self.server,
                                 ctx=SimpleNamespace(inject_message=lambda text, origin=None: injected.append((text, origin)) or True),
                                 _origin=lambda user, channel, thread=None: {"chat_id": channel, "user_id": user, "thread_id": thread})
        self.server.task["state"] = "cancelled"
        out = app_tasks.handle_cancel(bridge, {"user_id": USER, "channel_id": CHAT,
                                               "request": {"task_id": "task-1", "root_id": ROOT}})
        self.assertTrue(out["closed"] and out["told"])
        close = [b for m, u, b in self.server.calls if "/v2/commands" in u][0]
        self.assertEqual((close["action"], close["task"], close["root_id"]), ("close", "s.abc", ROOT))
        self.assertEqual(injected[0][1]["thread_id"], ROOT)
        self.assertIn("cancelled", injected[0][0])


class CommandTitleTests(Base):
    def test_browser_command_in_a_task_topic_carries_its_title(self):
        sent = []

        def run_v2(base, token, body, timeout_s, label):
            sent.append(body)
            return {"ok": True}

        env = dict(self.env, HERMES_SESSION_ACTOR_ID=USER, HERMES_SESSION_CHAT_ID=CHAT,
                   HERMES_SESSION_KEY="agent:p:mattermost:dm:" + CHAT + ":" + ROOT)
        with mock.patch.object(relay_browser, "_session", lambda name: env.get(name, "")), \
                mock.patch.object(app_tasks, "_session", lambda name: env.get(name, "")), \
                mock.patch.object(relay_browser, "_run_v2", run_v2), \
                mock.patch.object(relay_browser, "_previous_outcome", lambda *a: None):
            relay_browser._command_result("open", {"url": "http://127.0.0.1:8899/"})
        self.assertEqual(sent[0]["task_title"], "🛒 Buying coffee beans")
        self.assertEqual(sent[0]["root_id"], ROOT)
        self.assertTrue(sent[0]["task"].startswith("s."))

    def test_task_ended_guidance(self):
        out = json.loads(relay_browser._format("open", {"ok": False, "error": "task_ended", "state": "cancelled"}))
        self.assertIn("stop working on it", out["guidance"])


if __name__ == "__main__":
    unittest.main()
