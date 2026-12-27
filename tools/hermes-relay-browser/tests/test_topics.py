"""Tests of bot topics on the bot's side (relay_browser/topics.py): automatic titles and the rename tool.

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_topics -v
"""

from __future__ import annotations

import json
import sys
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import topics  # noqa: E402
import relay_browser  # noqa: E402

POST = "p" * 26
ROOT = "r" * 26
CHAT = "c" * 26
BASE = "https://mm.example"


class TitleTests(unittest.TestCase):
    def test_topic_root_turns(self):
        self.assertTrue(topics.is_topic_root_turn("", POST, "thread"))       # a top-level post, thread mode
        self.assertTrue(topics.is_topic_root_turn(POST, POST, ""))           # a session keyed by the root itself
        self.assertFalse(topics.is_topic_root_turn("", POST, "off"))         # a flat bot
        self.assertFalse(topics.is_topic_root_turn(ROOT, POST, "thread"))    # a reply in a topic
        self.assertFalse(topics.is_topic_root_turn("", "", "thread"))

    def test_clean_title(self):
        self.assertEqual(topics.clean_title('  "Trip to  Rome."  '), "Trip to Rome")
        self.assertEqual(topics.clean_title("«Поездка в Рим»"), "Поездка в Рим")
        self.assertEqual(len(topics.clean_title("x" * 200)), topics.MAX_TITLE)

    def test_make_title_uses_the_auxiliary_task(self):
        llm = mock.Mock()
        llm.complete_structured.return_value = SimpleNamespace(parsed={"title": "Rome trip."}, text="")
        self.assertEqual(topics.make_title(llm, "Plan a trip to Rome in May"), "Rome trip")
        kw = llm.complete_structured.call_args.kwargs
        self.assertEqual(kw["task"], topics.TITLE_TASK)
        self.assertIn("Plan a trip to Rome", kw["input"][0]["text"])

    def _session(self, values):
        return lambda name: values.get(name, "")

    def test_first_turn_titles_once_in_background(self):
        llm = mock.Mock()
        llm.complete_structured.return_value = SimpleNamespace(parsed={"title": "Rome trip"}, text="")
        done = threading.Event()
        calls = []

        def request(method, url, token, body=None, timeout_s=0):
            if method == "GET":
                return 200, {"titles": {}}
            calls.append((method, url, body))
            done.set()
            return 200, {"title": body["title"]}

        values = {"HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_CHAT_TYPE": "dm",
                  "HERMES_SESSION_MESSAGE_ID": POST, "HERMES_SESSION_CHAT_ID": "c" * 26}
        topics._titled.clear()
        with mock.patch.object(topics, "_ctx", SimpleNamespace(llm=llm)), \
                mock.patch.object(relay_browser, "_session", self._session(values)), \
                mock.patch.object(relay_browser, "_override", lambda name: ""), \
                mock.patch.object(topics, "_reply_mode", lambda: "thread"), \
                mock.patch.object(relay_browser, "_credentials", lambda: (BASE, "tok")), \
                mock.patch.object(relay_browser, "_request", request):
            self.assertIsNone(topics.on_llm_call(platform="mattermost", user_message="Plan a trip to Rome"))
            self.assertTrue(done.wait(5))
            topics.on_llm_call(platform="mattermost", user_message="Plan a trip to Rome")  # the same root again
        self.assertEqual(calls, [("PUT", f"{BASE}/plugins/org.relaychat.browser/v2/topics/{POST}", {"title": "Rome trip"})])

    def test_no_title_for_replies_commands_or_when_off(self):
        llm = mock.Mock()
        base_values = {"HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_CHAT_TYPE": "dm",
                       "HERMES_SESSION_MESSAGE_ID": POST}
        cases = [
            ({**base_values, "HERMES_SESSION_THREAD_ID": ROOT}, "a follow-up", ""),
            (base_values, "/status", ""),
            (base_values, "hello", "tool"),
            ({**base_values, "HERMES_SESSION_CHAT_TYPE": "channel"}, "hello", ""),
        ]
        topics._titled.clear()
        for values, text, setting in cases:
            with mock.patch.object(topics, "_ctx", SimpleNamespace(llm=llm)), \
                    mock.patch.object(relay_browser, "_session", self._session(values)), \
                    mock.patch.object(relay_browser, "_override", lambda name, s=setting: s if name == topics.TITLES_SWITCH else ""), \
                    mock.patch.object(topics, "_reply_mode", lambda: "thread"), \
                    mock.patch.object(relay_browser, "_credentials", lambda: (BASE, "tok")):
                topics.on_llm_call(platform="mattermost", user_message=text)
        llm.complete_structured.assert_not_called()


class ExistingTitleTests(unittest.TestCase):
    def test_a_titled_topic_is_left_alone(self):
        llm = mock.Mock()
        llm.complete_structured.return_value = SimpleNamespace(parsed={"title": "Mine"}, text="")
        calls = []

        def request(method, url, token, body=None, timeout_s=0):
            calls.append(method)
            return 200, {"titles": {POST: "Named by the bot"}}
        topics._title_in_background(llm, BASE, "tok", POST, "hello", request, "c" * 26)
        for _ in range(50):
            if calls:
                break
            threading.Event().wait(0.02)
        threading.Event().wait(0.1)
        # One GET (after the completion), no PUT over the existing title.
        self.assertEqual(calls, ["GET"])


class FlatBotTests(unittest.TestCase):
    def test_no_title_for_a_bot_that_answers_flat(self):
        llm = mock.Mock()
        values = {"HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_CHAT_TYPE": "dm", "HERMES_SESSION_MESSAGE_ID": POST}
        topics._titled.clear()
        with mock.patch.object(topics, "_ctx", SimpleNamespace(llm=llm)), \
                mock.patch.object(relay_browser, "_session", lambda name: values.get(name, "")), \
                mock.patch.object(relay_browser, "_override", lambda name: ""), \
                mock.patch.object(relay_browser, "_secret", lambda name: ""), \
                mock.patch.object(relay_browser, "_credentials", lambda: (BASE, "tok")):
            topics.on_llm_call(platform="mattermost", user_message="hello")
        llm.complete_structured.assert_not_called()


class ToolTests(unittest.TestCase):
    def run_tool(self, args, values, responses):
        calls = []

        def request(method, url, token, body=None, timeout_s=0):
            calls.append((method, url, body))
            return responses.pop(0)
        with mock.patch.object(relay_browser, "_session", lambda name: values.get(name, "")), \
                mock.patch.object(relay_browser, "_override", lambda name: ""), \
                mock.patch.object(relay_browser, "_credentials", lambda: (BASE, "tok")), \
                mock.patch.object(relay_browser, "_request", request):
            return json.loads(topics.handle_title(args)), calls

    def test_renames_the_current_thread(self):
        out, calls = self.run_tool({"title": "Rome, May"}, {"HERMES_SESSION_THREAD_ID": ROOT},
                                   [(200, {"title": "Rome, May"})])
        self.assertEqual(out, {"ok": True, "root_id": ROOT, "title": "Rome, May"})
        self.assertEqual(calls[0][1], f"{BASE}/plugins/org.relaychat.browser/v2/topics/{ROOT}")

    def test_a_reply_id_resolves_to_its_root(self):
        out, calls = self.run_tool({"title": "x", "root_id": POST}, {},
                                   [(400, {"error": "not_root"}), (200, {"root_id": ROOT}), (200, {"title": "x"})])
        self.assertTrue(out["ok"])
        self.assertEqual(out["root_id"], ROOT)
        self.assertEqual([c[0] for c in calls], ["PUT", "GET", "PUT"])

    def test_old_server_plugin(self):
        out, _ = self.run_tool({"title": "x"}, {"HERMES_SESSION_THREAD_ID": ROOT}, [(404, {})])
        self.assertEqual(out["error"], "plugin_missing")

    def test_no_topic(self):
        out, calls = self.run_tool({"title": "x"}, {}, [])
        self.assertEqual(out["error"], "no_topic")
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
