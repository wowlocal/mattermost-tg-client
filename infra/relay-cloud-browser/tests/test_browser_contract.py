"""Cross-tier regression tests without a live Mattermost or a browser."""
import asyncio
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "service"))
import engines  # noqa: E402
import executor_py as executor  # noqa: E402


class BrowserContractTest(unittest.IsolatedAsyncioTestCase):
    async def test_slow_load_probes_stay_on_the_committed_request(self):
        browser = executor.PyExecutor()
        view = SimpleNamespace()
        original = object()
        page = executor.AgentPage(browser, view)
        load = SimpleNamespace(request=original, is_loading=True)
        browser.loads[id(view)] = load
        nav = asyncio.get_running_loop().create_future()
        page.call = AsyncMock(return_value={"doc": "new-doc", "parsed": True, "quiet": 1500})
        self.assertFalse(await page._usable_document(nav, 1))
        nav.set_result(SimpleNamespace(request=object()))
        self.assertIsNone(await page._usable_document(nav, 1))
        page.call.assert_not_called()
        nav.result().request = original
        self.assertTrue(await page._usable_document(nav, 1))

        async def change(*_):
            load.request = object()
            return {"doc": "new-doc", "parsed": True, "quiet": 1500}

        page.call = change
        self.assertIsNone(await page._usable_document(nav, 1))

    async def test_slow_load_probe_timeout_does_not_freeze_or_cancel(self):
        browser = executor.PyExecutor()
        view = SimpleNamespace()
        page = executor.AgentPage(browser, view)
        request = object()
        browser.loads[id(view)] = SimpleNamespace(request=request, is_loading=True)
        nav = asyncio.get_running_loop().create_future()
        nav.set_result(SimpleNamespace(request=request))

        async def busy(*_):
            await asyncio.sleep(10)

        view.evaluate = busy
        self.assertIsNone(await page._usable_document(nav, 0.05))
        self.assertFalse(page.frozen)
        self.assertFalse(nav.cancelled())
        self.assertTrue(page.is_loading)
        view.evaluate = AsyncMock(return_value={"doc": "ready", "parsed": True, "quiet": 1000})
        self.assertTrue(await page._usable_document(nav, 1))

    def test_seed_languages_and_untrusted_options(self):
        raw = {"ua": "webview", "languages": ["ru", "ru-RU", "en-US", "ru\r\nX: bad"],
               "tz": "invalid/zone", "dpr": True, "extra_http_headers": {"X": "bad"}}
        clean = engines.start_profile(raw)
        self.assertEqual(clean, {"ua": "webview", "languages": ["ru", "ru-RU", "en-US"]})
        self.assertEqual(engines.accept_language(clean["languages"]), "ru,ru-RU;q=0.9,en-US;q=0.8,en;q=0.7")
        self.assertEqual(engines.accept_language(["en-US"]), "en-US,en;q=0.9")
        self.assertIsNone(engines.start_profile({"ua": "a\nb"}))
        self.assertIsNone(engines.start_profile(None))

    async def test_eval_invalidates_receipt_even_if_the_page_mark_does_not_change(self):
        browser = executor.PyExecutor()
        browser.last_seen = executor.Snapshot()
        browser._eval = AsyncMock(return_value={"ok": True})
        await browser._execute(None, SimpleNamespace(action="eval"))
        self.assertIsNone(browser.last_seen)

    async def test_native_accepts_profile_and_preserves_explicit_ua(self):
        engine = engines.MacWKEngine()
        engine.call = AsyncMock(return_value={"ok": True})
        profile = {"ua": "Example/1", "hardwareConcurrency": 7, "dpr": 3, "languages": ["en"]}
        for explicit in (None, "Pinned/1"):
            session = await engine.open(explicit, {"width": 390, "height": 844}, Mock(), site="shop.example", profile=profile)
            sent = engine.call.call_args.kwargs
            self.assertEqual(sent["ua"], explicit or profile["ua"])
            self.assertEqual(sent["viewport"], {"width": 390, "height": 844})
            self.assertEqual(set(sent), {"ua", "viewport", "session", "initScripts"})
            await session.close()
            self.assertFalse(engine.listeners)

    async def test_failed_open_cleans_listener(self):
        engine = engines.MacWKEngine()
        engine.call = AsyncMock(side_effect=RuntimeError("failed"))
        with self.assertRaises(RuntimeError):
            await engine.open(None, {}, Mock(), profile=None)
        self.assertFalse(engine.listeners)

    async def test_late_reply_does_not_break_other_sessions(self):
        engine = engines.MacWKEngine()
        engine.closing = True
        lines = asyncio.StreamReader()
        proc = SimpleNamespace(stdout=lines)
        engine.proc = proc
        loop = asyncio.get_running_loop()
        expired, live = loop.create_future(), loop.create_future()
        expired.cancel()
        engine.waiting = {1: expired, 2: live}
        for seq in (1, 2):
            lines.feed_data((json.dumps({"id": seq, "ok": True}) + "\n").encode())
        lines.feed_eof()
        await engine._read(proc)
        self.assertTrue(expired.cancelled())
        self.assertEqual(live.result()["id"], 2)
        self.assertFalse(engine.waiting)

    async def test_cancelled_helper_call_releases_pending_request(self):
        engine = engines.MacWKEngine()
        engine.alive = True
        started = asyncio.Event()
        async def hold():
            started.set()
            await asyncio.Event().wait()
        engine.proc = SimpleNamespace(stdin=SimpleNamespace(write=Mock(), drain=hold))
        pending = asyncio.create_task(engine.call("ping"))
        await asyncio.wait_for(started.wait(), 2)
        pending.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await pending
        self.assertFalse(engine.waiting)

    def test_bad_optional_settings_use_defaults(self):
        for vp in [None, {}, {"width": 0, "height": 600}, {"width": 999999, "height": 40},
                   {"width": 123, "height": True}, {"width": "300", "height": 900}]:
            self.assertEqual(engines.device_viewport(vp), {"width": 402, "height": 874})
        self.assertEqual(engines.device_context({"dpr": True, "ua": "example\nbad", "plugins": [1]}), {})

    def test_observation_limits_and_redaction(self):
        raw = {"text": "a" * 1700, "readyState": "interactive", "elements": [
            {"ref": "old", "index": 0, "kind": "input", "inputType": "password", "value": "test-secret",
             "context": {"title": "not for output", "text": "not for output"}},
            {"ref": "new", "index": 1, "kind": "button", "text": "В корзину",
             "context": {"title": "Чай", "text": "Чай 90 ₽", "unexpected": "omit me"}},
            {"ref": "field", "index": 2, "kind": "checkbox", "checked": False}
        ]}
        snapshot = executor.Snapshot.from_json(raw)
        output = snapshot.model_data(False, 1500, 60, {"old"}, "row")
        self.assertEqual(output["version"], 1)
        self.assertTrue(output["loading"])
        self.assertEqual(len(output["visible_text"]), 1500)
        self.assertEqual(output["sideways"], "row")
        secret, button, field = output["elements"]
        self.assertTrue(secret["secret"] and secret["filled"])
        self.assertNotIn("value", secret)
        self.assertNotIn("context", secret)
        self.assertNotIn("new", secret)
        self.assertNotIn("test-secret", json.dumps(output))
        self.assertTrue(button["new"])
        self.assertEqual(button["context"], {"title": "Чай", "text": "Чай 90 ₽"})
        self.assertIs(field["checked"], False)
        short = snapshot.model_data(False, 1500, 2, None, None)
        self.assertTrue(short["more_elements"])
        self.assertEqual(len(short["elements"]), 2)


if __name__ == "__main__":
    unittest.main()
