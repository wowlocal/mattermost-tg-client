"""Linux WebKit navigation checks. Run with the worker image and no external network."""
import asyncio
import sys
import time
import unittest
from pathlib import Path

from aiohttp import web
from aiohttp.test_utils import TestServer
from playwright.async_api import async_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "service"))
from executor_py import AgentPage, PyExecutor  # noqa: E402
from test_service import event  # noqa: E402


class NavigationTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        pw = await async_playwright().start()
        self.addAsyncCleanup(pw.stop)
        browser = await pw.webkit.launch()
        self.addAsyncCleanup(browser.close)
        context = await browser.new_context()
        self.addAsyncCleanup(context.close)
        self.page = await context.new_page()
        self.ex = PyExecutor()
        self.gate = asyncio.Event()
        self.addCleanup(self.gate.set)
        self.seen = asyncio.Event()
        self.loads = 0

        async def route(req):
            path = req.request.url.rsplit("/", 1)[-1]
            if path == "failed":
                self.loads += 1
                await req.abort()
                return
            if path in ("photo", "script", "delayed", "late-abort", "late-204"):
                self.seen.set()
                await self.gate.wait()
            if path in ("late-abort", "late-204"):
                self.loads += 1
                if path == "late-204":
                    await req.fulfill(status=204)
                else:
                    await req.abort()
                return
            if path == "photo":
                await req.fulfill(content_type="image/svg+xml", body='<svg xmlns="http://www.w3.org/2000/svg"/>')
            elif path == "script":
                await req.fulfill(content_type="text/javascript", body="document.title='ready'")
            else:
                self.loads += 1
                body = {"slow": "<img src=/photo>", "defer": "<script defer src=/script></script>",
                        "busy": "<img src=/photo><script>window.t=setInterval(()=>document.querySelector('p').textContent=Date.now(),70)</script>"}
                await req.fulfill(content_type="text/html", body=(
                    f"<!doctype html><title>{path}</title><p>Content</p><button>Continue</button>" + body.get(path, "")))

        await self.page.route("**/*", route)

    async def open(self, path, action="open"):
        url = "https://navigation.test/" + path
        result = await self.ex.execute(self.page, event(action, url=url, structured=True))
        self.assertTrue(result["ok"])
        self.assertEqual(result["url"], url)
        return result

    async def test_fresh_tab_primes_site_data_but_has_no_previous_document(self):
        from types import SimpleNamespace
        import engines
        notifications = []
        ctx = self.page.context
        es = engines.PWSession(SimpleNamespace(kind="webkit"), ctx, notifications.append)
        es.page = self.page
        es.pages.append(self.page)
        ctx.on("page", es.on_popup)
        result = await es.prime_origin("https://navigation.test", {
            "localStorage": {"login": "fixture"},
            "indexedDB": [{"name": "demo", "version": 1, "stores": [{
                "name": "content", "keyPath": None, "autoIncrement": False, "indexes": [],
                "records": [{"k": 3, "v": "full"}]}]}]})
        self.assertFalse(result.get("errors"))
        self.assertEqual(self.page.url, "about:blank")
        self.assertFalse(notifications)
        self.assertEqual(len(ctx.pages), 1)
        self.assertEqual(self.loads, 0)
        await self.open("one-use")
        self.assertEqual(self.loads, 1)
        self.assertEqual(await self.page.evaluate("localStorage.getItem('login')"), "fixture")
        self.assertEqual(await self.page.evaluate("sessionStorage.length"), 0)
        self.assertEqual(await self.page.evaluate("""() => new Promise((ok,fail)=>{
          const db=indexedDB.open('demo'); db.onerror=fail;
          db.onsuccess=()=>{ const v=db.result.transaction('content').objectStore('content').get(3);
          v.onsuccess=()=>ok(v.result);v.onerror=fail; };
        })"""), "full")
        self.assertEqual(await self.page.evaluate("history.length"), 1)

    async def test_compact_checkpoint_round_trips_structured_site_state(self):
        from types import SimpleNamespace
        import engines
        ctx = self.page.context
        es = engines.PWSession(SimpleNamespace(kind="webkit"), ctx, lambda *_: None)
        es.page = self.page
        es.pages.append(self.page)
        await self.open("one-use")
        await self.page.evaluate("""() => new Promise((ok,fail) => {
          localStorage.setItem("session", "x\\n</script>🔖");
          sessionStorage.setItem("draft", "test\\\\value");
          const q = indexedDB.open('sample', 1);
          q.onupgradeneeded = () => q.result.createObjectStore('entries');
          q.onerror = fail;
          q.onsuccess = () => {
            const db = q.result, tx = db.transaction('entries', 'readwrite');
            const store = tx.objectStore('entries');
            for (let i=0; i<128; ++i) {
              store.put({ id:i, tag: {__t: 'value'}, value: 'sample'.repeat(20),
                meta: new Map([[1, new Set([true, null, undefined])]]),
                binary: new Uint8Array([0,5,255]), num: 9007199254740993n, timestamp: new Date(i) },i);
            }
            tx.oncomplete=()=>{db.close();ok(true);};tx.onerror=fail;
          };
        })""")
        expected = await engines.EngineSession.dump(es)
        actual = await es.dump()
        self.assertEqual(expected["indexedDB"], actual["indexedDB"])
        self.assertEqual(128, len(actual["indexedDB"][0]["stores"][0]["records"]))
        self.assertEqual(expected["localStorage"], actual["localStorage"])
        self.assertEqual(expected["sessionStorage"], actual["sessionStorage"])
        self.assertEqual(expected["pageState"], actual["pageState"])
        # Install into an independent profile to ensure the fast path
        # doesn't merely see the source page's storage again.
        dest = await self.page.context.browser.new_context()
        self.addAsyncCleanup(dest.close)
        other = engines.PWSession(SimpleNamespace(kind="webkit"), dest, lambda *_: None)
        other.page = await dest.new_page()
        other.pages.append(other.page)
        seeded = await other.seed_origin("https://navigation.test", actual, replace=True)
        self.assertFalse(seeded.get("errors"))
        final = await other.dump()
        for field in ("indexedDB", "localStorage", "sessionStorage"):
            self.assertEqual(actual[field], final[field], field)

    async def test_slow_asset(self):
        start = time.monotonic()
        task = asyncio.create_task(self.open("slow"))
        await asyncio.wait_for(self.seen.wait(), 4)
        try:
            done, _ = await asyncio.wait({task}, timeout=7)
            self.assertIn(task, done, "the only pending request is a picture")
            result = task.result()
            elapsed = time.monotonic() - start
            self.assertGreaterEqual(elapsed, 2.9)
            self.assertEqual(result["title"], "slow")
            self.assertIn("Continue", str(result))
            self.assertIn("document ready", result["outcome"])
            self.assertEqual(await self.page.evaluate("document.readyState"), "interactive")
            self.assertEqual(self.loads, 1)
            print(f"Usable document returned at {elapsed:.2f}s with image still pending", flush=True)
        finally:
            self.gate.set()
            await task
        await self.page.wait_for_load_state("load", timeout=4000)
        self.assertTrue(await self.page.evaluate("document.images[0].complete"))

    async def test_follow_up_while_image_is_still_loading(self):
        try:
            await asyncio.wait_for(self.open("slow"), 7)
            # A local update must not wait for the background image.
            ap = AgentPage(self.ex, self.page)
            await self.page.evaluate("document.querySelector('button').textContent='Updated'")
            self.assertTrue(await asyncio.wait_for(ap.wait_for_settle(), 2))
            same = await asyncio.wait_for(self.open("slow"), 3)
            self.assertIn("Updated", str(same))
            self.assertEqual(self.loads, 1)
            other = await asyncio.wait_for(self.open("second"), 4)
            self.assertEqual(other["title"], "second")
            self.assertEqual(self.loads, 2)
        finally:
            self.gate.set()

    async def test_interruption_during_load_is_not_success(self):
        request = asyncio.create_task(self.ex.execute(self.page, event("open", url="https://navigation.test/defer")))
        try:
            await asyncio.wait_for(self.seen.wait(), 4)
            self.ex.interrupt("cancelled")
            result = await asyncio.wait_for(request, 2.5)
            self.assertFalse(result["ok"])
            self.assertEqual(result["error"], "stopped")
            # A different open supersedes the interrupted navigation.
            other = await asyncio.wait_for(self.open("second"), 4)
            self.assertEqual(other["title"], "second")
            self.assertEqual(self.loads, 2)
        finally:
            self.gate.set()

    async def test_interrupted_same_address_does_not_repeat_the_request(self):
        request = asyncio.create_task(self.ex.execute(self.page, event("open", url="https://navigation.test/delayed")))
        try:
            await asyncio.wait_for(self.seen.wait(), 4)
            self.ex.interrupt("cancelled")
            self.assertEqual((await asyncio.wait_for(request, 2.5))["error"], "stopped")
            follow = asyncio.create_task(self.open("delayed"))
            await asyncio.sleep(.4)
            self.gate.set()
            self.assertEqual((await asyncio.wait_for(follow, 4))["title"], "delayed")
            self.assertEqual(self.loads, 1)
        finally:
            self.gate.set()

    async def _interrupt_navigation(self, path):
        await self.open("first")
        url = "https://navigation.test/" + path
        request = asyncio.create_task(self.ex.execute(self.page, event("open", url=url)))
        await asyncio.wait_for(self.seen.wait(), 4)
        self.ex.interrupt("cancelled")
        self.assertEqual((await asyncio.wait_for(request, 2.5))["error"], "stopped")
        return url

    async def _check_rejected_interrupted_open(self, path):
        url = await self._interrupt_navigation(path)
        follow = asyncio.create_task(self.ex.execute(self.page, event("open", url=url)))
        await asyncio.sleep(.3)
        self.gate.set()
        result = await asyncio.wait_for(follow, 4)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"], "action_failed")
        self.assertIs(result["navigation_failed"], True)
        self.assertEqual(self.loads, 2)

    async def test_rejoined_abort(self):
        await self._check_rejected_interrupted_open("late-abort")

    async def test_rejoined_no_content(self):
        await self._check_rejected_interrupted_open("late-204")

    async def test_redirect_finished_before_rejoin(self):
        # Playwright's route.fulfill cannot serve HTTP redirects.
        await self.page.unroute("**/*")
        app = web.Application()

        async def handler(request):
            self.loads += 1
            if request.path == "/once":
                self.seen.set()
                await self.gate.wait()
                raise web.HTTPFound("/account")
            return web.Response(text="<title>account</title><p>Ready</p>", content_type="text/html")

        app.router.add_get("/once", handler)
        app.router.add_get("/account", handler)
        async with TestServer(app) as server:
            url = str(server.make_url("/once"))
            request = asyncio.create_task(self.ex.execute(self.page, event("open", url=url)))
            try:
                await asyncio.wait_for(self.seen.wait(), 4)
                self.ex.interrupt("cancelled")
                self.assertEqual((await asyncio.wait_for(request, 2.5))["error"], "stopped")
            finally:
                self.gate.set()
            await self.page.wait_for_url(str(server.make_url("/account")), timeout=5000)
            self.assertEqual(self.loads, 2)
            result = await self.ex.execute(self.page, event("open", url=url))
            self.assertTrue(result["ok"])
            self.assertEqual(result["title"], "account")
            self.assertEqual(self.loads, 2, "the one-time redirect was replayed")

    async def test_failed_navigation_is_not_the_previous_document(self):
        await self.open("first")
        await self.open("first#section", "navigate")
        self.assertEqual(self.loads, 1)
        result = await self.ex.execute(self.page, event("navigate", url="https://navigation.test/failed"))
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"], "action_failed")
        self.assertIs(result["navigation_failed"], True)
        self.assertEqual(self.loads, 2)

    async def test_short_load_uses_its_load_event(self):
        task = asyncio.create_task(self.open("slow"))
        await asyncio.wait_for(self.seen.wait(), 4)
        await asyncio.sleep(.2)
        self.gate.set()
        result = await task
        self.assertNotIn("still loading", result["outcome"])
        self.assertEqual(await self.page.evaluate("document.readyState"), "complete")

    async def test_dont_return_previous_page(self):
        self.assertEqual((await self.open("first"))["title"], "first")
        task = asyncio.create_task(self.open("delayed", "navigate"))
        await asyncio.wait_for(self.seen.wait(), 4)
        try:
            done, _ = await asyncio.wait({task}, timeout=4.4)
            self.assertFalse(done, "the new main resource has not committed")
        finally:
            self.gate.set()
        result = await task
        self.assertEqual(result["title"], "delayed")
        self.assertEqual(self.loads, 2)

    async def test_deferred_script_must_finish(self):
        task = asyncio.create_task(self.open("defer"))
        await asyncio.wait_for(self.seen.wait(), 4)
        try:
            done, _ = await asyncio.wait({task}, timeout=4.4)
            self.assertFalse(done, "deferred script has not run yet")
        finally:
            self.gate.set()
        self.assertEqual((await task)["title"], "ready")

    async def test_mutations_restart_quiet_period(self):
        task = asyncio.create_task(self.open("busy"))
        await asyncio.wait_for(self.seen.wait(), 4)
        try:
            done, _ = await asyncio.wait({task}, timeout=4.4)
            self.assertFalse(done, "page is still mutating")
            await self.page.evaluate("clearInterval(window.t);document.querySelector('p').textContent='settled'")
            start = time.monotonic()
            done, _ = await asyncio.wait({task}, timeout=3.0)
            self.assertIn(task, done)
            self.assertGreaterEqual(time.monotonic() - start, .9)
            self.assertTrue(task.result()["ok"])
        finally:
            self.gate.set()
            await task


if __name__ == "__main__":
    unittest.main()
