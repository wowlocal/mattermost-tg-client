"""Tests of the live summary and the person's options (relay_browser/progress_summary.py, progress.py;
docs/relay-agent-progress.md, "0.25.4").

Run from tools/hermes-relay-browser:
    python3 -m unittest tests.test_progress_summary -v
"""

from __future__ import annotations

import asyncio
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import progress, progress_summary as ps  # noqa: E402

FIXTURE = Path(__file__).resolve().parent / "fixtures" / "progress_devbot_turns.json"
TOOLISH = ("client_", "relay_", "tool_", "_")


class Clock:
    def __init__(self, t=1000.0):
        self.t = t

    def __call__(self):
        return self.t


def recorded_windows():
    for turn in json.loads(FIXTURE.read_text()):
        steps = []
        for s in turn["steps"]:
            key = (s.get("preview") or "").split(" ")[0] if "template" in s["tool"] else ""
            steps.append(ps.WindowStep(tool=s["tool"], text=s.get("recorded_text", ""), key=key))
            yield s["tool"], ps.Window(steps=list(steps[-4:]), lang="ru")


class ClassifierTests(unittest.TestCase):
    def test_recorded_turns(self):
        c = ps.RulesClassifier()
        verdicts = [(tool, c.classify(w)) for tool, w in recorded_windows()]
        hits = [v for _, v in verdicts if not v.is_other]
        self.assertGreaterEqual(len(hits) / len(verdicts), 0.6, verdicts)
        by_tool = {tool: v.key for tool, v in verdicts}
        self.assertEqual(by_tool["web_search"], "web")
        self.assertEqual(by_tool["client_browser_open"], "navigate")
        for key in ps.CATEGORIES:
            for lang in ("ru", "en"):
                icon, text = ps.text_for(key, lang)
                self.assertTrue(icon and text)
                for bad in TOOLISH:
                    self.assertNotIn(bad, text)

    def test_reasoning_steers(self):
        c = ps.RulesClassifier()
        w = ps.Window(steps=[ps.WindowStep("client_browser_snapshot", "Смотрю на страницу")],
                      reasoning="Теперь сравню цены: у A STORE дешевле, чем у AppleStore72, сравним доставку.", lang="ru")
        v = c.classify(w)
        self.assertEqual(v.key, "compare")
        self.assertEqual(v.why, "reasoning")

    def test_cart_and_search_labels(self):
        c = ps.RulesClassifier()
        self.assertEqual(c.classify(ps.Window([ps.WindowStep("client_browser_click", label="В корзину")])).key, "cart")
        self.assertEqual(c.classify(ps.Window([ps.WindowStep("client_browser_type", label="Поиск по сайту"),
                                               ps.WindowStep("client_browser_press", key="Enter")])).key, "search_site")

    def test_unsure_is_other(self):
        c = ps.RulesClassifier()
        self.assertTrue(c.classify(ps.Window([ps.WindowStep("tool_describe")])).is_other)
        self.assertTrue(c.classify(ps.Window([])).is_other)


class ModelTierTests(unittest.TestCase):
    def test_clean_model_text(self):
        self.assertEqual(ps.clean_model_text(" «сравниваю цены в двух магазинах». "), "Сравниваю цены в двух магазинах")
        self.assertIsNone(ps.clean_model_text("calling client_browser_open"))
        self.assertIsNone(ps.clean_model_text(""))
        self.assertIsNone(ps.clean_model_text("one two three four five six seven eight nine ten eleven"))
        self.assertEqual(ps.clean_model_text("one two three four five six seven eight nine"),
                         "One two three four five six seven eight")

    def test_summarizer_with_a_fake_llm(self):
        seen = {}

        class FakeLLM:
            def complete(self, messages, **kw):  # Hermes' sync call, on a helper thread
                import threading
                seen["thread"] = threading.current_thread().name
                seen["messages"], seen["kw"] = messages, kw
                return SimpleNamespace(text="Ищу самую низкую цену", usage=SimpleNamespace(input_tokens=90, output_tokens=6))
        s = ps.ModelSummarizer(FakeLLM(), "task")
        w = ps.Window([ps.WindowStep("client_browser_type", "Ввожу текст")], reasoning="думаю", lang="ru")
        result = asyncio.run(s.summarize(w))
        self.assertEqual((result.text, result.tokens_in, result.tokens_out), ("Ищу самую низкую цену", 90, 6))
        self.assertEqual(seen["thread"], "relay_browser-progress-summary")
        self.assertEqual(seen["kw"]["task"], "task")
        self.assertEqual(seen["kw"]["max_tokens"], 30)
        self.assertIn("Russian", seen["messages"][0]["content"])

    def test_timeout_abandons_and_caps_live_calls(self):
        import threading
        release = threading.Event()

        class Slow:
            def complete(self, messages, **kw):
                release.wait(5)
                return SimpleNamespace(text="поздно", usage=None)
        s = ps.ModelSummarizer(Slow(), "task", timeout_s=0.05, max_live=1)

        async def run():
            with self.assertRaises(asyncio.TimeoutError):
                await s.summarize(ps.Window([]))
            with self.assertRaises(RuntimeError):  # the abandoned call still runs
                await s.summarize(ps.Window([]))
        asyncio.run(run())
        release.set()


class PrefsTests(unittest.TestCase):
    def test_parse_and_caps(self):
        self.assertEqual(progress.parse_prefs({"summary": "llm", "cadence": 5, "reasoning": "short", "at": 7}),
                         {"summary": "llm", "cadence": 5.0, "reasoning": "short", "at": 7})
        self.assertEqual(progress.parse_prefs('{"summary":"bogus"}'),
                         {"summary": "off", "cadence": 10.0, "reasoning": "hidden", "at": 0})
        self.assertIsNone(progress.parse_prefs(None))
        self.assertEqual(progress.effective("llm", "rules", progress.SUMMARY_LEVELS), "rules")
        self.assertEqual(progress.effective("llm", "off", progress.SUMMARY_LEVELS), "off")
        self.assertEqual(progress.effective("full", "short", progress.REASONING_LEVELS), "short")

    def test_dispatch_stores_and_persists(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "relay_browser" / "progress_prefs.json"
            entry = progress.Entry("p", prefs=progress.PrefsStore(path), summary_cap="rules", min_cadence=5)
            post = {"user_id": "u1", "props": {"relay_progress_prefs": {"summary": "llm", "cadence": 5, "reasoning": "full", "at": 200}}}
            entry.on_dispatch(event=SimpleNamespace(raw_message=post))
            # Another device with an older choice does not undo it.
            older = {"user_id": "u1", "props": {"relay_progress_prefs": {"summary": "off", "at": 100}}}
            entry.on_dispatch(event=SimpleNamespace(raw_message=older))
            options = entry.options_for("u1")
            self.assertEqual((options["summary"], options["cadence"], options["reasoning"]), ("rules", 5.0, "full"))
            self.assertEqual(progress.PrefsStore(path).get("u1")["summary"], "llm")  # survives a restart
            self.assertEqual(entry.options_for("someone")["summary"], "off")  # default: off


class TurnSummaryTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.turn = progress.Turn(lang="ru", now=self.clock, summary_mode="rules", cadence=5, reasoning_mode="hidden")

    def test_cadence_activity_and_narration(self):
        t = self.turn
        t.tool_started("web_search", None, {"query": "iphone"})
        self.clock.t += 6
        self.assertTrue(t.summary_due())
        t.summary_window()
        self.assertFalse(t.summary_due())  # nothing new
        t.tool_started("client_browser_open", None, {"url": "https://a.ru"})
        self.clock.t += 2
        self.assertFalse(t.summary_due())  # too soon
        self.clock.t += 4
        self.assertTrue(t.summary_due())
        t.tool_started("relay_task_update", None, {"progress": "Ищу iPhone"})
        self.clock.t += 1
        self.assertFalse(t.summary_due())  # the agent's own words are fresher

    def test_window_withholds_typed_text_and_redacts(self):
        t = self.turn
        t.labels = {3: "Поиск"}
        t.tool_started("client_browser_type", None, {"index": 3, "text": "секрет123"})
        t.reasoning_available("I typed секрет123 into the box, api_key=sk-abcdefghijklmnopqrstuvwxyz0123")
        w = t.summary_window()
        payload = ps.window_payload(w)
        self.assertNotIn("секрет123", payload)
        self.assertNotIn("sk-abcdefghijklmnopqrstuvwxyz0123", payload)
        self.assertEqual(w.steps[0].label, "Поиск")

    def test_summary_heads_the_line_then_ages_out(self):
        t = self.turn
        t.tool_started("web_search", None, {"query": "x"})
        t.add_summary("Ищу в интернете", "🔎", "rules", "tools")
        props = t.props()
        self.assertEqual(props["current"]["text"], "Ищу в интернете")
        self.assertEqual(props["summaries"][0]["src"], "rules")
        self.clock.t += 60  # stays until replaced
        self.assertEqual(t.props()["current"]["text"], "Ищу в интернете")
        before = t.signature()
        t.summary_unsure()  # the rules came back unsure: the step again
        self.assertNotEqual(t.signature(), before)  # and the side task writes it
        self.assertEqual(t.props()["current"]["text"], "Ищу в интернете: «x»")
        t.add_summary("Сравниваю варианты", "⚖️", "rules", "tools")
        t.tool_started("client_browser_click", None, {"index": 1, "say": "Открываю отзывы"})
        self.assertEqual(t.props()["current"]["text"], "Открываю отзывы")  # the agent's own words win
        t.finish()
        self.assertNotEqual(t.props()["current"]["text"], "")

    def test_short_reasoning(self):
        t = progress.Turn(lang="en", now=self.clock, reasoning_mode="short")
        t.reasoning_available("First I open the shop. Then I search for the phone and compare.")
        props = t.props(full=True)
        self.assertEqual(props["reasoning"][0]["text"], "First I open the shop.")
        self.assertEqual(props["reasoning_mode"], "short")
        hidden = progress.Turn(lang="en", now=self.clock, reasoning_mode="hidden", summary_mode="rules")
        hidden.reasoning_available("secret plan")
        self.assertNotIn("reasoning", hidden.props(full=True))
        self.assertTrue(hidden.reasoning)  # still read for the summary


class EntrySummaryTests(unittest.TestCase):
    def _turn(self, mode):
        turn = progress.Turn(lang="ru", summary_mode=mode, cadence=5)
        turn.metrics = ps.Metrics()
        return turn

    def test_rules_then_model(self):
        calls = []

        class FakeSummarizer:
            name = "llm"
            last_usage = (80, 5)

            async def summarize(self, window):
                calls.append(window)
                return ps.Summary("Разбираюсь, что делать дальше", 80, 5)
        entry = progress.Entry("p", summarizer=FakeSummarizer())

        async def run():
            hit = self._turn("llm")
            hit.tool_started("web_search", None, {"query": "x"})
            hit.summarized_at = -100
            await entry._summarize(hit)
            other = self._turn("llm")
            other.tool_started("tool_describe", None, {})
            other.summarized_at = -100
            await entry._summarize(other)
            await asyncio.sleep(0.05)
            return hit, other
        hit, other = asyncio.run(run())
        self.assertEqual(hit.summaries[-1]["src"], "rules")
        self.assertEqual(hit.metrics.rules_hits, 1)
        self.assertEqual(other.summaries[-1]["text"], "Разбираюсь, что делать дальше")
        self.assertEqual((other.metrics.rules_misses, other.metrics.llm_calls, other.metrics.llm_ok), (1, 1, 1))
        self.assertIn("llm 1 calls", other.metrics.line())
        self.assertEqual(other.metrics.llm_tokens_in, 80)

    def test_rules_only_never_calls_the_model(self):
        class Boom:
            async def summarize(self, window):
                raise AssertionError("no model in rules mode")
        entry = progress.Entry("p", summarizer=Boom())
        turn = self._turn("rules")
        turn.tool_started("tool_describe", None, {})
        turn.summarized_at = -100
        asyncio.run(entry._summarize(turn))
        self.assertEqual(turn.metrics.llm_calls, 0)
        self.assertFalse(turn.summaries)

    def test_model_timeout_keeps_the_line(self):
        class Slow:
            last_usage = None

            async def summarize(self, window):
                raise asyncio.TimeoutError
        entry = progress.Entry("p", summarizer=Slow())
        turn = self._turn("llm")
        turn.tool_started("tool_describe", None, {})
        turn.summarized_at = -100

        async def run():
            await entry._summarize(turn)
            await asyncio.sleep(0.05)
        asyncio.run(run())
        self.assertEqual(turn.metrics.llm_timeouts, 1)
        self.assertFalse(turn.summaries)
        self.assertFalse(turn.llm_busy)
        self.assertFalse(turn.llm_off)

        async def again():  # a second timeout in a row: no more model calls this turn
            turn.tool_started("tool_search", None, {})
            turn.summarized_at = -100
            await entry._summarize(turn)
            await asyncio.sleep(0.05)
        asyncio.run(again())
        self.assertTrue(turn.llm_off)

    def test_budget_per_turn(self):
        class Never:
            async def summarize(self, window):
                raise AssertionError("over budget")
        entry = progress.Entry("p", summarizer=Never())
        turn = self._turn("llm")
        turn.metrics.llm_calls = progress.MAX_LLM_CALLS
        turn.tool_started("tool_describe", None, {})
        turn.summarized_at = -100
        asyncio.run(entry._summarize(turn))
        self.assertTrue(turn.llm_off)

    def test_turn_log(self):
        with tempfile.TemporaryDirectory() as tmp:
            entry = progress.Entry("p")
            entry.log_path = Path(tmp) / "progress.jsonl"
            turn = self._turn("rules")
            turn.options = {"user": "abcdefghijk", "person": {"summary": "rules"}}
            turn.add_summary("Ищу в интернете", "🔎", "rules", "tools")
            turn.finish()
            entry._log_turn(turn, "done")
            line = json.loads(entry.log_path.read_text().splitlines()[0])
            self.assertEqual((line["person"], line["summary"], line["summaries"][0]["text"]), ("abcdefgh", "rules", "Ищу в интернете"))


if __name__ == "__main__":
    unittest.main()
