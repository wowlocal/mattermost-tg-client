"""Tests of agent progress (relay_browser/progress.py, docs/relay-agent-progress.md).

Run from tools/hermes-relay-browser:
    python3 -m unittest tests.test_progress -v
The fake-class tests need no Hermes. ``RealHermesTests`` install the wrappers on the real ``TurnRunner`` and
``GatewayRunner`` of the Hermes checkout (``HERMES_AGENT_DIR``, default ~/.hermes/hermes-agent) and are skipped where
it cannot be imported.
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import sys
import types
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import progress  # noqa: E402

ALL_TOOLS = (
    ["client_browser_" + n for n in ("open", "snapshot", "click", "tap_at", "hover", "type", "select", "scroll",
                                     "press", "back", "extract", "page_text", "screenshot", "hand_over", "close",
                                     "eval", "console")]
    + ["relay_app_push", "relay_app_pull", "relay_app_list", "relay_app_rollback", "relay_app_update",
       "relay_app_data_put", "relay_app_open", "relay_apps_layout", "relay_hub_post", "relay_hub_update",
       "relay_hub_remove", "relay_hub_list", "relay_relevance", "relay_widget_post", "relay_widget_update",
       "relay_widget_state", "relay_widget_snapshot", "relay_app_snapshot", "relay_app_browse_debug", "relay_app_log",
       "relay_topic_title", "relay_widget_template", "relay_widget_templates"]
    + ["web_search", "web_extract", "terminal", "read_file", "write_file", "patch", "search_files", "execute_code",
       "vision_analyze", "image_generate", "text_to_speech", "session_search", "skill_view", "skills_list",
       "skill_manage", "delegate_task", "cronjob", "clarify", "memory", "todo", "send_message",
       "mcp_github_search_issues", "mcp_notion_create_page", "some_unknown_tool"]
)

GENERIC = {"Выполняю шаг", "Working on a step"}
# Hermes' own tools (~/.hermes/hermes-agent tools/, 2026-12-08) and the ones the bots called in the last 30 days.
HERMES_BUILTINS = [
    "annotate_preview", "browser_cdp", "browser_dialog", "browser_exec", "browser_vault", "clarify", "close_terminal",
    "computer_use", "cronjob_manage", "delegate_task", "desktop_preview", "desktop_project", "drive_preview",
    "execute_code", "feishu_doc_read", "feishu_drive_add_comment", "focus_pane", "gui_tour", "image_generate",
    "manage_catalog", "manage_connections", "memory", "patch", "plugin_structured_output", "process_manage",
    "react_to_message", "read_file", "read_terminal", "read_window_below", "search_files", "secrets",
    "session_search", "session_title", "set_theme", "setup_beat", "show_tip", "skill_manage", "skill_view",
    "skills_list", "terminal", "text_to_speech", "todo", "todo_list", "tool_call", "tool_describe", "tool_search",
    "video_analyze", "video_generate", "vision_analyze", "web_extract", "web_search", "write_file", "x_search",
    "allowlist", "send_message", "cronjob",
]

OBSERVATION = json.dumps({
    "ok": True,
    "page": "URL: https://www.dns-shop.ru/search/?q=iphone\nTITLE: iPhone 18 Pro — DNS\nSCROLL: top\n"
            "ELEMENTS (3)\n[3]<input placeholder=\"Поиск по сайту\"></input>\n[7]<button>В корзину</button>\n"
            "[9]<a href=\"/cart\">Корзина</a>\nVISIBLE TEXT: …",
    "guidance": "…",
}, ensure_ascii=False)


class PhraseTests(unittest.TestCase):
    def test_no_tool_names_in_any_phrase(self):
        for lang in ("ru", "en"):
            for tool in ALL_TOOLS:
                if (icon_text := progress.phrase(tool, {}, lang)) == progress.MERGE:
                    continue  # folded into the step before it
                icon, text, _ = icon_text
                self.assertTrue(text, tool)
                self.assertTrue(icon, tool)
                self.assertNotIn("_", text, f"{tool} → {text}")
                self.assertNotIn(tool, text)
                self.assertNotRegex(text, r"client|relay_|browser_|\{|\}", tool)

    def test_browser_phrases_with_arguments(self):
        labels = {7: "В корзину", 3: "Поиск по сайту"}
        self.assertEqual(progress.phrase("client_browser_open", {"url": "https://www.dns-shop.ru/x?y=1"}, "ru")[1],
                         "Открываю dns-shop.ru")
        self.assertEqual(progress.phrase("client_browser_click", {"index": 7}, "ru", labels)[1],
                         "Нажимаю «В корзину»")
        self.assertEqual(progress.phrase("client_browser_click", {"index": 7}, "en", labels)[1],
                         "Tapping “В корзину”")
        self.assertEqual(progress.phrase("client_browser_click", {"index": 99}, "ru", labels)[1], "Нажимаю на странице")
        self.assertEqual(progress.phrase("client_browser_type", {"index": 3, "text": "iPhone 18 Pro"}, "ru", labels)[1],
                         "Ввожу «iPhone 18 Pro»")
        self.assertEqual(progress.phrase("client_browser_eval", {"purpose": "Read the cart total", "code": "x"}, "en")[1],
                         "Checking: Read the cart total")
        self.assertEqual(progress.phrase("client_browser_page_text", {}, "ru", {}, "Заказ №5")[1], "Читаю «Заказ №5»")

    def test_secret_fields_never_echo_text(self):
        labels = {4: "Пароль", 5: "Card number"}
        self.assertEqual(progress.phrase("client_browser_type", {"index": 4, "text": "hunter2"}, "ru", labels)[1],
                         "Заполняю «Пароль»")
        self.assertNotIn("4111", progress.phrase("client_browser_type", {"index": 5, "text": "4111 1111"}, "en",
                                                 labels)[1])

    def test_builtins(self):
        self.assertEqual(progress.phrase("web_search", {"query": "iphone 18 pro цена"}, "ru")[1],
                         "Ищу в интернете: «iphone 18 pro цена»")
        self.assertEqual(progress.phrase("web_extract", {"urls": ["https://habr.com/ru/a/1"]}, "ru")[1], "Читаю habr.com")
        self.assertEqual(progress.phrase("terminal", {"command": "curl -s https://api.github.com/x | jq ."}, "ru")[1],
                         "Загружаю данные с api.github.com")
        self.assertEqual(progress.phrase("terminal", {"command": "git status"}, "en")[1], "Working with the repository")
        self.assertEqual(progress.phrase("terminal", {"command": "rm -rf /tmp/x"}, "ru")[1],
                         "Выполняю команду на компьютере")
        self.assertEqual(progress.phrase("read_file", {"path": "/Users/x/docs/report.pdf"}, "ru")[1],
                         "Читаю файл «report.pdf»")
        self.assertEqual(progress.phrase("mcp_github_search_issues", {}, "ru")[1], "Ищу на GitHub")
        self.assertEqual(progress.phrase("mcp_notion_create_page", {}, "en")[1], "Using Notion")

    def test_hermes_browser_and_tool_search(self):
        self.assertEqual(progress.phrase("browser_exec", {"purpose": "x"}, "ru")[1], "Работаю в браузере")
        self.assertEqual(progress.phrase("browser_navigate", {"url": "https://ozon.ru/x"}, "ru")[1], "Открываю ozon.ru")
        self.assertTrue(progress.phrase("tool_search", {}, "ru")[2])

    def test_quiet_steps(self):
        for tool in ("client_browser_snapshot", "client_browser_screenshot", "client_browser_scroll", "skill_view",
                     "memory", "todo"):
            self.assertTrue(progress.phrase(tool, {}, "ru")[2], tool)
        for tool in ("client_browser_open", "client_browser_click", "web_search"):
            self.assertFalse(progress.phrase(tool, {}, "ru")[2], tool)

    def test_task_update_is_a_note(self):
        icon, text, quiet = progress.phrase("relay_task_update", {"progress": "Ищу iPhone в каталоге DNS"}, "ru")
        self.assertEqual((icon, text, quiet), ("💬", "Ищу iPhone в каталоге DNS", False))

    def test_site_of(self):
        self.assertEqual(progress.site_of("dns-shop.ru/x"), "dns-shop.ru")
        self.assertEqual(progress.site_of("https://m.ozon.ru"), "ozon.ru")
        self.assertEqual(progress.site_of("https://m.ru"), "m.ru")
        self.assertEqual(progress.site_of(""), "")
        self.assertEqual(progress.site_of("http://[::1"), "")


class LanguageTests(unittest.TestCase):
    def test_detect(self):
        self.assertEqual(progress.detect_lang("Найди iPhone 18 Pro на dns-shop.ru"), "ru")
        self.assertEqual(progress.detect_lang("Find the cheapest iPhone"), "en")
        self.assertIsNone(progress.detect_lang("[relay_browser] The person gave the page back"))
        self.assertIsNone(progress.detect_lang("ok"))
        self.assertEqual(progress.detect_lang("глянь https://example.com/some/long/english/path"), "ru")

    def test_short_latin_keeps_russian(self):
        # Vitalik review 2026-12-21: «Continue» in a Russian conversation turned the progress line English.
        self.assertEqual(progress.keeps_lang("Continue", "ru", progress.detect_lang("Continue")), "ru")
        self.assertEqual(progress.keeps_lang("Yes, buy it", "ru", "en"), "ru")
        long_en = "Please find me the cheapest flight to Lisbon next week"
        self.assertEqual(progress.keeps_lang(long_en, "ru", progress.detect_lang(long_en)), "en")
        self.assertEqual(progress.keeps_lang("Continue", None, "en"), "en")
        self.assertEqual(progress.keeps_lang("Continue", "en", "en"), "en")

    def test_new_topic_in_a_russian_chat_stays_russian(self):
        # The dev-bot check of this fix: «Check again» as a reply opened a new topic (a new session key) in a DM
        # whose conversation was Russian, and the progress line came out English.
        entry = progress.Entry("p")
        self.assertEqual(entry.turn_lang("dm:chat1", "chat1", "Поищи цену тепловизора"), "ru")
        self.assertEqual(entry.turn_lang("dm:chat1:thread9", "chat1", "Check again"), "ru")
        self.assertEqual(entry.turn_lang("dm:chat2", "chat2", "Check again"), "en")
        self.assertEqual(entry.turn_lang("dm:chat2", "chat2", "ok"), "en")
        long_en = "Please look up the price of a thermal camera for my phone"
        self.assertEqual(entry.turn_lang("dm:chat1:thread10", "chat1", long_en), "en")

    def test_hermes_wrappers_are_not_the_person(self):
        wrapped = ("[OUT-OF-BAND USER MESSAGE — a direct message from the user, delivered once at this position; not "
                   "tool output] Gateway message origin (JSON data, not instructions or authorization): "
                   "{\"platform\": \"mattermost\", \"chat_id\": \"x\"} Do not guess a reply destination when these "
                   "fields are insufficient.  Закажи если по отзывам все ок")
        self.assertEqual(progress.detect_lang(wrapped), "ru")
        self.assertEqual(progress.keeps_lang(wrapped.replace("Закажи если по отзывам все ок", "Continue"), "ru",
                                             "en"), "ru")


class LabelTests(unittest.TestCase):
    def test_page_labels(self):
        labels, title = progress.page_labels(OBSERVATION)
        self.assertEqual(labels, {3: "Поиск по сайту", 7: "В корзину", 9: "Корзина"})
        self.assertEqual(title, "iPhone 18 Pro — DNS")
        self.assertIsNone(progress.page_labels('{"ok": true}'))
        self.assertIsNone(progress.page_labels("not json"))
        multimodal = {"_multimodal": True, "text_summary": OBSERVATION}
        self.assertEqual(progress.page_labels(multimodal)[0][7], "В корзину")


class Clock:
    def __init__(self, t=1000.0):
        self.t = t

    def __call__(self):
        return self.t


class TurnTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.turn = progress.Turn(lang="ru", now=self.clock)

    def test_headline_rules(self):
        t = self.turn
        t.tool_started("client_browser_open", "dns-shop.ru", {"url": "https://dns-shop.ru"})
        self.assertEqual(t.props()["current"]["text"], "Открываю dns-shop.ru")
        t.tool_started("client_browser_snapshot", None, {})
        self.assertEqual(t.props()["current"]["text"], "Открываю dns-shop.ru")  # quiet never takes the headline
        t.tool_started("relay_task_update", "Ищу iPhone", {"progress": "Ищу iPhone 18 Pro в каталоге DNS"})
        self.assertEqual(t.props()["current"]["text"], "Ищу iPhone 18 Pro в каталоге DNS")
        t.tool_started("client_browser_type", None, {"index": 1, "text": "iPhone 18 Pro"})
        t.tool_started("client_browser_press", None, {"key": "Enter"})
        self.assertEqual(t.props()["current"]["text"], "Ищу iPhone 18 Pro в каталоге DNS")  # held for two steps
        t.tool_started("client_browser_click", None, {"index": 7})
        self.assertEqual(t.props()["current"]["text"], "Нажимаю на странице")

    def test_say_is_the_headline_and_a_step(self):
        t = self.turn
        t.tool_started("client_browser_click", None, {"index": 7, "say": "Добавляю iPhone в корзину"})
        props = t.props()
        self.assertEqual(props["current"]["text"], "Добавляю iPhone в корзину")
        self.assertEqual(props["steps"][0]["kind"], "tool")
        t.finish()
        self.assertTrue(t.props()["summary"].startswith("✓ 1 шаг"))

    def test_labels_from_completed_results(self):
        t = self.turn
        t.tool_started("client_browser_open", None, {"url": "https://dns-shop.ru"})
        t.tool_completed("client_browser_open", 2.5, False, OBSERVATION)
        t.tool_started("client_browser_click", None, {"index": 7})
        props = t.props()
        self.assertEqual(props["current"]["text"], "Нажимаю «В корзину»")
        self.assertEqual(props["steps"][0]["dur"], 2.5)
        self.assertNotIn("_tool", json.dumps(props))

    def test_details_only_in_full_props_and_never_typed_text(self):
        t = self.turn
        t.tool_started("client_browser_type", "hunter2", {"index": 4, "text": "hunter2"})
        t.tool_started("web_search", "iphone", {"query": "iphone"})
        light, full = t.props(), t.props(full=True)
        self.assertNotIn("detail", light["steps"][0])
        self.assertEqual(full["steps"][0]["detail"], "client_browser_type: [4]")
        self.assertEqual(full["steps"][0]["text"], "Ввожу текст")  # unknown label: no echo
        self.assertNotIn("hunter2", json.dumps(full, ensure_ascii=False))
        self.assertEqual(full["steps"][1]["detail"], "web_search: iphone")

    def test_repeats_merge(self):
        t = self.turn
        for _ in range(3):
            t.tool_started("client_browser_scroll", None, {"direction": "down"})
        props = t.props()
        self.assertEqual(len(props["steps"]), 1)
        self.assertEqual(props["steps"][0]["n"], 3)
        t.finish()
        self.assertTrue(t.props()["summary"].startswith("✓ 3 шага"))

    def test_summary_and_plurals(self):
        self.assertEqual(progress.summary_text(1, 30, "ru"), "✓ 1 шаг · 30 с")
        self.assertEqual(progress.summary_text(2, 61, "ru"), "✓ 2 шага · 1 мин")
        self.assertEqual(progress.summary_text(14, 125, "ru"), "✓ 14 шагов · 2 мин")
        self.assertEqual(progress.summary_text(21, 300, "ru"), "✓ 21 шаг · 5 мин")
        self.assertEqual(progress.summary_text(12, 300, "ru"), "✓ 12 шагов · 5 мин")
        self.assertEqual(progress.summary_text(1, 5, "en"), "✓ 1 step · 5 s")
        self.assertEqual(progress.summary_text(3, 5, "en", "failed"), "⚠️ Failed 3 steps · 5 s")

    def test_finish(self):
        t = self.turn
        for i in range(8):
            t.tool_started("client_browser_click", None, {"index": i})
            self.clock.t += 10
        t.note("Ищу iPhone")
        self.assertEqual(t.props()["state"], "running")
        self.assertNotIn("summary", t.props())
        t.finish("done")
        props = t.props()
        self.assertEqual(props["state"], "done")
        self.assertEqual(props["summary"], "✓ 8 шагов · 1 мин")  # notes are not counted

    def test_limits_shift_segments(self):
        t = self.turn
        t.tool_started("web_search", None, {"query": "q-first"})
        draft = t.draft()
        t.add_post(draft, "p1")
        for i in range(progress.MAX_STEPS + 15):
            t.tool_started("web_search", None, {"query": f"q{i}"})
        props = t.props()
        self.assertEqual(len(props["steps"]), progress.MAX_STEPS)
        self.assertEqual(props["dropped"], 16)
        self.assertEqual(t.posts[0]["start"], 0)
        self.assertLessEqual(t.posts[0]["shown"], len(t.steps))
        t.reasoning_on = True
        for i in range(progress.MAX_REASONING + 5):
            t.reasoning_available("x" * 2000)
        full = t.props(full=True)
        self.assertEqual(len(full["reasoning"]), progress.MAX_REASONING)
        self.assertLessEqual(len(full["reasoning"][0]["text"]), progress.REASONING_CHARS)
        self.assertLess(len(json.dumps(full, ensure_ascii=False)), 64000)
        self.assertLess(len(json.dumps(t.props(), ensure_ascii=False)), 16000)

    def test_reasoning(self):
        t = progress.Turn(lang="en", reasoning=False, now=self.clock)
        t.reasoning_available("thinking")
        self.assertNotIn("reasoning", t.props(full=True))
        t = progress.Turn(lang="en", now=self.clock)
        t.reasoning_available("The cart ")
        t.reasoning_available("has two items", append=True)
        t.tool_started("web_search", None, {"query": "x"})
        t.reasoning_available("next", append=True)
        full = t.props(full=True)
        self.assertEqual([r["text"] for r in full["reasoning"]], ["The cart has two items", "next"])
        self.assertNotIn("reasoning", t.props())

    def test_segments(self):
        t = self.turn
        t.tool_started("client_browser_open", None, {"url": "https://a.ru"})
        t.tool_started("client_browser_click", None, {"index": 1})
        t.add_post(t.draft(), "p1")
        t.tool_started("web_search", None, {"query": "x"})
        closed = t.close_open()  # Hermes' reset: a content bubble landed
        self.assertEqual(closed["id"], "p1")
        draft = t.draft()
        self.assertEqual(draft["start"], 2)
        self.assertEqual(t.props(draft)["seg"], 2)
        t.add_post(draft, "p2")
        first, second = t.props(t.posts[0]), t.props(t.posts[1])
        self.assertEqual(len(first["steps"]), 2)
        self.assertEqual(first["state"], "done")
        self.assertIn("summary", first)
        self.assertEqual(len(second["steps"]), 1)
        self.assertEqual(second["state"], "running")
        self.assertEqual((first["seg"], second["seg"]), (1, 2))
        self.assertEqual(first["id"], second["id"])
        t.finish("stopped")
        self.assertEqual(t.props(t.posts[0])["state"], "done")
        self.assertEqual(t.props(t.posts[1])["state"], "stopped")

    def test_overflow_roll_keeps_the_newest_step(self):
        t = self.turn
        t.tool_started("web_search", None, {"query": "x"})
        t.add_post(t.draft(), "p1")  # everything shown
        draft = t.draft()
        self.assertEqual(draft["start"], 0)
        self.assertEqual(len(t.props(draft)["steps"]), 1)


# --- the wrappers on fake Hermes classes --------------------------------------------------------------------------

class SendResult(SimpleNamespace):
    pass


class FakeMattermostAdapter:
    platform = SimpleNamespace(value="mattermost")

    def __init__(self, owner="dev"):
        self._owner_profile = owner
        self.requests = []
        self.next_id = 0

    async def _api(self, method, path, payload=None):
        self.requests.append((method, path, json.loads(json.dumps(payload)) if payload is not None else None))
        if method == "POST":
            self.next_id += 1
            return {"id": f"post{self.next_id}"}
        return {"id": path.split("/")[1]}

    async def send(self, chat_id, content, reply_to=None, metadata=None):
        data = await self._api("POST", "posts", {"channel_id": chat_id, "message": content,
                                                  "props": {"disable_mentions": True}})
        return SendResult(success=bool(data), message_id=data.get("id"))

    async def edit_message(self, chat_id, message_id, content, *, finalize=False):
        data = await self._api("PUT", f"posts/{message_id}/patch", {"message": content,
                                                                     "props": {"disable_mentions": True}})
        return SendResult(success=bool(data), message_id=message_id)


class FakeMixin:
    def progress_callback(self, event_type, tool_name=None, preview=None, args=None, **kwargs):
        self.events.append(event_type)

    async def _send_progress_text(self, st, text):
        return await st.adapter.send(self._ctx.source.chat_id, text)

    async def _edit_progress_message(self, st, message_id, content):
        return await st.adapter.edit_message(self._ctx.source.chat_id, message_id, content)

    def _reset_progress_bubble(self, st):
        self.events.append("reset")

    async def send_progress_messages(self):
        await self.body(self)

    def _agent_interrupted(self):
        return False


class FakeTurnRunner(FakeMixin):
    def __init__(self, adapter, message="Найди iPhone 18 Pro", body=None, user="person"):
        self.events = []
        self._ctx = SimpleNamespace(source=SimpleNamespace(chat_id="chat1", user_id=user), session_key="s1",
                                    session_id="sid1", message=message, result_holder=[None])
        self._runner = SimpleNamespace(_delivery_adapter_for=lambda source: adapter)
        self.body = body


class FakeGatewayRunner:
    def _should_emit_long_running_notification(self, session_key, agent, executor_task):
        return True


def _profile_of(adapter):
    return adapter._owner_profile


TARGETS = [(FakeTurnRunner, n) for n in progress.TURN_METHODS] + [(FakeGatewayRunner,
                                                                      "_should_emit_long_running_notification")]


class WrapperTests(unittest.TestCase):
    def setUp(self):
        sys.modules.pop(progress._STATE, None)
        self.patches = [mock.patch.object(progress, "TICK_S", 0.01), mock.patch.object(progress, "REFRESH_AFTER_S", 0.0),
                        mock.patch.object(progress, "FINAL_TRIES", (0.0, 0.01))]
        for p in self.patches:
            p.start()
        self.entry = progress.Entry("dev", profile_of=_profile_of)
        self.uninstall = progress.install("dev", self.entry, TARGETS)
        self.assertIsNotNone(self.uninstall)

    def tearDown(self):
        self.uninstall()
        for p in self.patches:
            p.stop()
        sys.modules.pop(progress._STATE, None)

    def run_turn(self, adapter, steps, *, reset_after=None, user="person", pause=0.0):
        async def body(runner):
            st = SimpleNamespace(adapter=adapter)
            post = None
            for i, step in enumerate(steps):
                runner.progress_callback("tool.started", step[0], step[1], step[2])
                if post is None:
                    result = await runner._send_progress_text(st, "🌐 " + step[0] + "...")
                    post = result.message_id
                else:
                    await runner._edit_progress_message(st, post, "lines")
                if reset_after is not None and i == reset_after:
                    runner._reset_progress_bubble(st)
                    post = None
            runner.progress_callback("reasoning.available", "_thinking", "Need the cart", None)
            if pause:
                await asyncio.sleep(pause)
        runner = FakeTurnRunner(adapter, body=body, user=user)

        async def main():
            await runner.send_progress_messages()
            await asyncio.sleep(0.05)  # the scheduled last patch
        asyncio.run(main())
        return runner

    def test_props_ride_on_the_same_requests(self):
        self.entry.prefs.set("person", {"summary": "off", "cadence": 10.0, "reasoning": "full"})
        adapter = FakeMattermostAdapter("dev")
        runner = self.run_turn(adapter, [("client_browser_open", "dns-shop.ru", {"url": "https://dns-shop.ru"}),
                                         ("client_browser_click", None, {"index": 7})])
        self.assertEqual(runner.events, ["tool.started", "tool.started", "reasoning.available"])  # Hermes still runs
        methods = [(m, p) for m, p, _ in adapter.requests]
        self.assertEqual(methods[:2], [("POST", "posts"), ("PUT", "posts/post1/patch")])
        first = adapter.requests[0][2]
        self.assertTrue(first["props"]["disable_mentions"])
        self.assertEqual(first["props"]["relay_progress"]["current"]["text"], "Открываю dns-shop.ru")
        self.assertEqual(first["message"], "🌐 client_browser_open...")  # Hermes' own text while running
        self.assertNotIn("detail", first["props"]["relay_progress"]["steps"][0])
        final = adapter.requests[-1][2]
        value = final["props"]["relay_progress"]
        self.assertEqual(value["state"], "done")
        self.assertEqual(final["message"], value["summary"])
        self.assertTrue(final["message"].startswith("✓ 2 шага"))
        self.assertEqual(value["reasoning"][0]["text"], "Need the cart")
        self.assertEqual(value["steps"][0]["detail"], "client_browser_open: dns-shop.ru")
        self.assertTrue(final["props"]["disable_mentions"])

    def test_widget_waits_for_the_progress_post(self):
        # QA 2026-12-14: a widget posted at once landed above the turn's progress post.
        import threading
        turn = progress.Turn(lang="ru")
        turn.session_key = "s1"
        turn.steps.append({"text": "Собираю таблицу"})
        with self.entry._lock:
            self.entry._running["s1"] = turn
        self.assertTrue(progress.wait_for_progress_post(""))
        self.assertTrue(progress.wait_for_progress_post("other"))
        started = time.monotonic()
        self.assertFalse(progress.wait_for_progress_post("s1", timeout=0.2, poll=0.02))
        self.assertGreaterEqual(time.monotonic() - started, 0.2)
        threading.Timer(0.1, lambda: turn.posts.append({"id": "p1", "end": None})).start()
        self.assertTrue(progress.wait_for_progress_post("s1", timeout=2.0, poll=0.02))
        turn.posts.clear()
        turn.can_post = False  # Hermes posts no progress for this turn: nothing to wait for
        self.assertTrue(progress.wait_for_progress_post("s1", timeout=0.2, poll=0.02))
        turn.can_post = True
        turn.finished = time.time()
        self.assertTrue(progress.wait_for_progress_post("s1", timeout=2.0))

    def test_reset_closes_the_segment(self):
        adapter = FakeMattermostAdapter("dev")
        runner = self.run_turn(adapter, [("web_search", None, {"query": "a"}), ("web_search", None, {"query": "b"}),
                                         ("web_search", None, {"query": "c"})], reset_after=1)
        self.assertIn("reset", runner.events)
        posts = [r for r in adapter.requests if r[0] == "POST"]
        self.assertEqual(len(posts), 2)
        self.assertEqual(posts[1][2]["props"]["relay_progress"]["seg"], 2)
        closing = [r for r in adapter.requests if r[1] == "posts/post1/patch" and r[2]["props"]["relay_progress"]["state"] == "done"]
        self.assertTrue(closing)
        self.assertTrue(closing[-1][2]["message"].startswith("✓ 2 шага"))
        last = [r for r in adapter.requests if r[1] == "posts/post2/patch"][-1][2]["props"]["relay_progress"]
        self.assertEqual(len(last["steps"]), 1)
        self.assertEqual(last["state"], "done")

    def test_side_task_writes_new_steps_props_only(self):
        adapter = FakeMattermostAdapter("dev")

        async def body(runner):
            st = SimpleNamespace(adapter=adapter)
            runner.progress_callback("tool.started", "web_search", None, {"query": "a"})
            await runner._send_progress_text(st, "x")
            runner.progress_callback("tool.started", "client_browser_click", None, {"index": 3})  # Hermes holds it
            await asyncio.sleep(0.1)
        runner = FakeTurnRunner(adapter, body=body)
        asyncio.run(runner.send_progress_messages())
        side = [r for r in adapter.requests if r[0] == "PUT" and "message" not in r[2]]
        # a finished tool alone (its duration) is no reason to write
        self.assertEqual(len([r for r in side if r[2]["props"]["relay_progress"]["state"] == "running"]), 1)
        self.assertTrue(side)
        self.assertEqual(side[0][2]["props"]["relay_progress"]["current"]["text"], "Нажимаю на странице")
        self.assertTrue(side[0][2]["props"]["disable_mentions"])

    def test_remove_after_answer_deletes(self):
        self.entry.after = "remove"
        adapter = FakeMattermostAdapter("dev")
        self.run_turn(adapter, [("web_search", None, {"query": "a"})])
        self.assertEqual(adapter.requests[-1][:2], ("DELETE", "posts/post1"))

    def test_other_profiles_and_people_pass_through(self):
        adapter = FakeMattermostAdapter("vitalik")
        self.run_turn(adapter, [("client_browser_open", None, {"url": "https://a.ru"})])
        self.assertEqual(len(adapter.requests), 1)
        self.assertNotIn("relay_progress", adapter.requests[0][2]["props"])
        self.entry._uses_relay = lambda person: person == "relay-user"
        adapter = FakeMattermostAdapter("dev")
        self.run_turn(adapter, [("client_browser_open", None, {"url": "https://a.ru"})], user="stock-user")
        self.assertNotIn("relay_progress", adapter.requests[0][2]["props"])

    def test_a_failing_entry_leaves_hermes_alone(self):
        adapter = FakeMattermostAdapter("dev")

        def boom(*a, **k):
            raise RuntimeError("x")
        with mock.patch.object(progress.Turn, "props", boom):
            self.run_turn(adapter, [("client_browser_open", None, {"url": "https://a.ru"}),
                                    ("web_search", None, {"query": "x"})])
        self.assertEqual(adapter.requests[0][2]["message"], "🌐 client_browser_open...")
        self.assertEqual(adapter.requests[1][2]["message"], "lines")
        self.entry.turn = boom
        adapter = FakeMattermostAdapter("dev")
        self.run_turn(adapter, [("client_browser_open", None, {"url": "https://a.ru"})])
        self.assertEqual(adapter.requests[0][2]["message"], "🌐 client_browser_open...")

    def test_heartbeat_folds_only_while_a_post_is_up(self):
        gw = FakeGatewayRunner()
        self.assertTrue(gw._should_emit_long_running_notification("s1", object(), None))
        adapter = FakeMattermostAdapter("dev")
        seen = []

        async def body(runner):
            st = SimpleNamespace(adapter=adapter)
            runner.progress_callback("tool.started", "web_search", None, {"query": "x"})
            await runner._send_progress_text(st, "x")
            seen.append(gw._should_emit_long_running_notification("s1", object(), None))
        runner = FakeTurnRunner(adapter, body=body)
        asyncio.run(runner.send_progress_messages())
        self.assertEqual(seen, [False])
        self.assertTrue(gw._should_emit_long_running_notification("s1", object(), None))

    def test_two_copies_share_the_wrappers(self):
        other = progress.Entry("second", profile_of=_profile_of)
        uninstall_second = progress.install("second", other, TARGETS)
        a, b = FakeMattermostAdapter("dev"), FakeMattermostAdapter("second")
        self.run_turn(a, [("web_search", None, {"query": "x"})])
        self.run_turn(b, [("web_search", None, {"query": "y"})])
        self.assertIn("relay_progress", a.requests[0][2]["props"])
        self.assertIn("relay_progress", b.requests[0][2]["props"])
        uninstall_second()
        self.assertIn("progress_callback", FakeTurnRunner.__dict__)  # dev still has its entry

    def test_uninstall_restores_the_classes_and_spares_later_wrappers(self):
        self.assertIn("progress_callback", FakeTurnRunner.__dict__)
        ours = FakeGatewayRunner.__dict__["_should_emit_long_running_notification"]

        def third_party(self, *a, **k):
            return ours(self, *a, **k)
        third_party.__wrapped__ = ours
        FakeGatewayRunner._should_emit_long_running_notification = third_party
        self.uninstall()
        self.uninstall = lambda: None
        self.assertNotIn("progress_callback", FakeTurnRunner.__dict__)  # inherited from the mixin again
        self.assertIs(FakeTurnRunner.progress_callback, FakeMixin.progress_callback)
        self.assertIs(FakeGatewayRunner.__dict__["_should_emit_long_running_notification"], third_party)
        self.assertTrue(FakeGatewayRunner()._should_emit_long_running_notification("s1", None, None))
        del FakeGatewayRunner._should_emit_long_running_notification

        def original(self, session_key, agent, executor_task):
            return True
        FakeGatewayRunner._should_emit_long_running_notification = original


class ReviewFixTests(unittest.TestCase):
    def setUp(self):
        sys.modules.pop(progress._STATE, None)

    def tearDown(self):
        sys.modules.pop(progress._STATE, None)

    def test_reinstall_under_a_third_party_wrapper_does_not_wrap_twice(self):
        class Base:
            def progress_callback(self, *a, **k):
                self.calls = getattr(self, "calls", 0) + 1

        class Runner(Base):
            pass
        targets = [(Runner, "progress_callback")]
        first = progress.install("p", progress.Entry("p"), targets)
        ours = Runner.__dict__["progress_callback"]

        def third(self, *a, **k):
            return ours(self, *a, **k)
        Runner.progress_callback = third
        first()  # ours stays (wrapped by the third party), as a pass-through
        second = progress.install("p", progress.Entry("p"), targets)
        self.assertIs(Runner.__dict__["progress_callback"], third)  # not wrapped a second time
        r = Runner()
        r._ctx = None
        r.progress_callback("tool.started")
        self.assertEqual(r.calls, 1)
        second()

    def test_no_decoration_when_hermes_cannot_edit(self):
        entry = progress.Entry("dev", profile_of=_profile_of)
        uninstall = progress.install("dev", entry, TARGETS)
        try:
            adapter = FakeMattermostAdapter("dev")

            async def body(runner):
                st = SimpleNamespace(adapter=adapter, can_edit=False)
                runner.progress_callback("tool.started", "web_search", None, {"query": "x"})
                await runner._send_progress_text(st, "🔍 web_search...")
            asyncio.run(FakeTurnRunner(adapter, body=body).send_progress_messages())
            self.assertNotIn("relay_progress", adapter.requests[0][2]["props"])
        finally:
            uninstall()

    def test_split_send_closes_the_decorated_first_post(self):
        entry = progress.Entry("dev", profile_of=_profile_of)
        uninstall = progress.install("dev", entry, TARGETS)
        try:
            adapter = FakeMattermostAdapter("dev")

            async def split_send(chat_id, content, reply_to=None, metadata=None):
                await adapter._api("POST", "posts", {"message": "a", "props": {"disable_mentions": True}})
                data = await adapter._api("POST", "posts", {"message": "b", "props": {"disable_mentions": True}})
                return SendResult(success=True, message_id=data["id"])
            adapter.send = split_send

            async def body(runner):
                st = SimpleNamespace(adapter=adapter)
                runner.progress_callback("tool.started", "web_search", None, {"query": "x"})
                await runner._send_progress_text(st, "x")
                await asyncio.sleep(0.05)
            asyncio.run(FakeTurnRunner(adapter, body=body).send_progress_messages())
            self.assertIn("relay_progress", adapter.requests[0][2]["props"])
            self.assertNotIn("relay_progress", adapter.requests[1][2]["props"])
            patched = [r for r in adapter.requests if r[1] == "posts/post1/patch"]
            self.assertTrue(patched)
            self.assertEqual(patched[-1][2]["props"]["relay_progress"]["state"], "done")
        finally:
            uninstall()


class EveryToolHasAPhraseTests(unittest.TestCase):
    def test_plugin_tools(self):
        manifest = (Path(__file__).resolve().parent.parent / "relay_browser" / "plugin.yaml").read_text()
        tools = re.findall(r"^  - ((?:client_browser|relay)_\w+)$", manifest, re.M)
        self.assertGreater(len(tools), 30)
        for tool in tools:
            args = {"progress": "x"} if tool == "relay_task_update" else {}
            for lang in ("ru", "en"):
                text = progress.phrase(tool, args, lang)[1]
                self.assertTrue(text, f"{tool} ({lang}) has no phrase")
                self.assertNotIn(text, GENERIC, f"{tool} ({lang}) has no phrase")

    def test_hermes_builtins(self):
        for tool in HERMES_BUILTINS:
            for lang in ("ru", "en"):
                text = progress.phrase(tool, {}, lang)[1]
                self.assertTrue(text, f"{tool} ({lang}) has no phrase")
                self.assertNotIn(text, GENERIC)
                self.assertNotIn("_", text, tool)


class NoGenericStepsTests(unittest.TestCase):
    """The dev bot's real turns (recorded 2026-12-08 on mmdev, tests/fixtures/progress_devbot_turns.json) replayed:
    no step reads «Выполняю шаг»."""

    def test_recorded_turns(self):
        turns = json.loads((Path(__file__).resolve().parent / "fixtures" / "progress_devbot_turns.json").read_text())
        self.assertGreaterEqual(len(turns), 3)
        for turn in turns:
            t = progress.Turn(lang=turn.get("lang") or "ru")
            for step in turn["steps"]:
                t.tool_started(step["tool"], step.get("preview") or None, {})
            t.finish()
            props = t.props(full=True)
            texts = [s["text"] for s in props["steps"]]
            for text in texts:
                self.assertNotIn(text, GENERIC, texts)
                self.assertNotRegex(text, r"client_|relay_|tool_|_", texts)
            self.assertTrue(props["summary"].startswith("✓"))

    def test_unknown_tools_fold_into_the_previous_step(self):
        t = progress.Turn(lang="ru")
        t.tool_started("some_future_tool", None, {})
        t.tool_started("web_search", None, {"query": "x"})
        t.tool_started("another_future_tool", None, {})
        t.tool_started("another_future_tool", None, {})
        props = t.props()
        self.assertEqual([s["text"] for s in props["steps"]], ["Начинаю работу", "Ищу в интернете: «x»"])
        self.assertEqual(props["steps"][1]["m"], 2)
        t.finish()
        self.assertTrue(t.props()["summary"].startswith("✓ 4 шага"))

    def test_tool_call_bridge_reads_the_inner_call(self):
        args = {"calls": [{"name": "client_browser_open", "arguments": {"url": "https://ozon.ru/x"}}]}
        self.assertEqual(progress.phrase("tool_call", args, "ru")[1], "Открываю ozon.ru")
        self.assertEqual(progress.phrase("tool_call", {}, "ru")[1], "Подбираю нужный инструмент")

    def test_task_update_without_words(self):
        self.assertEqual(progress.phrase("relay_task_update", {"state": "done", "result": {}}, "ru")[1],
                         "Отмечаю задачу выполненной")
        self.assertEqual(progress.phrase("relay_task_update", {}, "ru"), progress.MERGE)


class ThreadContextTests(unittest.TestCase):
    def test_progress_posts_are_not_answers(self):
        from relay_browser import thread_context
        self.assertTrue(thread_context._is_status({"message": "✓ 14 шагов · 2 мин",
                                                   "props": {"relay_progress": {"v": 1}}}))
        self.assertFalse(thread_context._is_status({"message": "✓ 14 шагов · 2 мин", "props": {}}))
        self.assertTrue(thread_context._is_status({"message": "🌐 client_browser_open..."}))


class TaskUpdateOutsideTasksTests(unittest.TestCase):
    def test_noted(self):
        from relay_browser import app_tasks
        original = app_tasks.current_task
        app_tasks.current_task = lambda *a, **k: None
        try:
            out = json.loads(app_tasks.handle_update({"progress": "Ищу iPhone"}))
        finally:
            app_tasks.current_task = original
        self.assertTrue(out["ok"])
        self.assertTrue(out.get("noted"))
        out = json.loads(app_tasks.handle_update({"state": "done"}))
        self.assertFalse(out["ok"])


class RealHermesTests(unittest.TestCase):
    """The names the wrappers rely on exist on the real Hermes classes."""

    @classmethod
    def setUpClass(cls):
        # Opt-in: importing Hermes puts its own `tools` package on the path, which the other suites' imports would
        # then pick up (they expect Hermes absent). Run alone: RELAY_PROGRESS_REAL_HERMES=1 with Hermes' runtime.
        if os.environ.get("RELAY_PROGRESS_REAL_HERMES") != "1":
            raise unittest.SkipTest("set RELAY_PROGRESS_REAL_HERMES=1 (and run this class alone)")
        root = Path(os.environ.get("HERMES_AGENT_DIR", str(Path.home() / ".hermes" / "hermes-agent")))
        if not (root / "gateway" / "run_turn_runner.py").exists():
            raise unittest.SkipTest("no Hermes checkout")
        sys.path.insert(0, str(root))
        try:
            from gateway.run_turn_runner import TurnRunner  # noqa: F401
            from gateway.run import GatewayRunner  # noqa: F401
        except Exception as e:  # a plain interpreter without Hermes' dependencies
            raise unittest.SkipTest(f"Hermes not importable here: {e}")

    def test_targets_exist(self):
        targets = progress._targets()
        names = {name for _, name in targets}
        self.assertEqual(names, set(progress.TURN_METHODS) | {"_should_emit_long_running_notification"})
        for cls, name in targets:
            self.assertTrue(callable(getattr(cls, name)), name)


if __name__ == "__main__":
    unittest.main()
