"""A page whose engine is stuck, on the real browser. Run with the worker image (Linux) and no external network."""
import asyncio
import base64
import os
import shutil
import signal
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

import psutil
from playwright.async_api import async_playwright

import test_returns as R
from test_service import event
from test_units import RC, make_cloud

E = RC.E
WEBM = base64.b64decode(
    "GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQJChYECGFOAZwEAAAAAAAJAEU2bdLpNu4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHWTb"
    "uMU6uEElTDZ1OsggEyTbuMU6uEHFO7a1OsggIq7AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmsCrXsYMPQkBNgIxMYXZmNjMuMS4xMDFXQYxMYXZmNjMuMS"
    "4xMDFEiYhAeQAAAAAAABZUrmvXrgEAAAAAAABO14EBc8WIm02Gw7c8Y++cgQAitZyDdW5kiIEAhoVWX1ZQOYOBASPjg4QF9eEA4JCwgRC6gRCa"
    "gQJVsIRVuYEBVe6BAOwBAAAAAAAAAgAAElTDZ/5zc59jwIBnyJlFo4dFTkNPREVSRIeMTGF2ZjYzLjEuMTAxc3PZY8CLY8WIm02Gw7c8Y+9nyK"
    "RFo4dFTkNPREVSRIeXTGF2YzYzLjEuMTAxIGxpYnZweC12cDlnyKFFo4hEVVJBVElPTkSHkzAwOjAwOjAwLjQwMDAwMDAwMAAfQ7Z18OeBAKOs"
    "gQAAgIJJg0IAAPAA9gA4JBwYQgAAMHAAAEqn//uQgb///wgIP///+4mHAACjk4EAZACGAECSnABJQAADIAAAQkCjk4EAyACGAECSnABKwAADIA"
    "AAQkCjk4EBLACGAECSnABJwAADIAAAQkAcU7trkbuPs4EAt4r3gQHxggG18IED")
PAGE = """<!doctype html><title>app</title><p id=who>signed out</p><script>
const open = () => new Promise((ok) => { const r = indexedDB.open("auth", 1);
  r.onupgradeneeded = () => r.result.createObjectStore("keys"); r.onsuccess = () => ok(r.result); });
window.signIn = async () => { localStorage.setItem("account", "demo"); const db = await open();
  await new Promise((ok) => { const t = db.transaction("keys", "readwrite"); t.objectStore("keys").put("secret", "key");
    t.oncomplete = ok; }); db.close(); };
(async () => { const db = await open(); const r = db.transaction("keys").objectStore("keys").get("key");
  r.onsuccess = () => { if (r.result === "secret" && localStorage.getItem("account"))
    document.getElementById("who").textContent = "signed in"; db.close(); }; })();
</script>"""


def browser_processes():
    return {p.pid for p in psutil.process_iter(["name"]) if p.info["name"] in ("WPEWebProcess", "WPENetworkProcess", "MiniBrowser",
                                                                              "WPENetworkProce")}


class FrozenTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.pw = await async_playwright().start()
        self.addAsyncCleanup(self.pw.stop)
        self.engine = await E.PlaywrightEngine(self.pw, "webkit").start()
        self.addAsyncCleanup(self.engine.browser.close)
        self.before = browser_processes()
        allow = patch.object(E.NP, "check_url", AsyncMock(return_value=(True, "")))      # no DNS here
        allow.start()
        self.addCleanup(allow.stop)
        make = self.engine.open

        async def local(*a, **k):
            s = await make(*a, **k)

            async def page(route):
                if route.request.url.endswith(".webm"):
                    await route.fulfill(content_type="video/webm", body=WEBM)
                else:
                    await route.fulfill(content_type="text/html", body=PAGE)
            await s.ctx.route(R.ORIGIN + "/app**", page)
            return s
        self.engine.open = local

    def freeze(self):
        """Every page process started since asyncSetUp stops answering, as in a deadlock."""
        for pid in browser_processes() - self.before:
            if psutil.Process(pid).name() == "WPEWebProcess":
                os.kill(pid, signal.SIGSTOP)

    async def test_the_next_open_after_a_freeze_is_signed_in(self):
        c = make_cloud()
        self.addCleanup(shutil.rmtree, Path(c.args.secret_file).parent)
        c.engine = self.engine
        h = c.hold(R.USER, R.SITE)
        c.plugin.routes[R.SITE] = {"site": R.SITE, "state": "committed", "epoch": 1, "device": R.PHONE}
        c.adopt(h, dict(user_id=R.USER, site=R.SITE, device=R.PHONE, epoch=1, need=True, cloud_first=True,
                        hide_at=(time.time() - 11) * 1000, fresh=[R.KEY],
                        tasks=[dict(bot="bot", task="tab", url=R.ORIGIN + "/app")]))
        await c.takeover(h, "need")

        async def run(cid, action, **args):
            await c.run_command(h, dict(event(action, task="tab", **args), id=cid, bot_user_id="bot"), h.epoch)
            return c.plugin.results[cid]
        opened = await run("1", "open", url=R.ORIGIN + "/app")
        self.assertTrue(opened["ok"], opened)
        first = h.pages[R.KEY]["es"]
        self.assertEqual(await first.page.inner_text("#who"), "signed out")
        await first.page.evaluate("signIn()")
        self.assertTrue((await run("2", "snapshot"))["ok"])

        self.freeze()
        self.assertEqual((await run("3", "snapshot"))["error"], "page_frozen")
        again = await run("4", "open", url=R.ORIGIN + "/app")
        self.assertTrue(again["ok"], again)
        es = h.pages[R.KEY]["es"]
        self.assertIsNot(es, first)
        await es.page.wait_for_function("document.getElementById('who').textContent === 'signed in'", timeout=5000)
        self.assertTrue((await run("5", "snapshot"))["ok"])
        await asyncio.gather(*c.closing)
        self.assertFalse(os.path.exists(first.profile))
        await es.close()
        await asyncio.sleep(0.5)
        self.assertFalse(browser_processes() - self.before)

    async def test_a_silent_loop_plays_once_and_other_media_is_untouched(self):
        s = await self.engine.open(None, {"width": 390, "height": 844}, lambda e: None, site=R.SITE)
        try:
            await s.page.goto(R.ORIGIN + "/app")
            got = await s.page.evaluate("""async (src) => {
              const make = (muted) => { const v = document.createElement("video"); v.loop = true; v.muted = muted;
                v.playsInline = true; v.src = src; document.body.append(v); return v; };
              const silent = make(true), loud = make(false);
              const ended = new Promise((ok) => { silent.onended = () => ok(true); setTimeout(() => ok(false), 8000); });
              await silent.play(); loud.play().catch(() => 0);
              return [await ended, silent.loop, loud.loop]; }""", R.ORIGIN + "/app.webm")
            self.assertEqual(got, [True, False, True])
        finally:
            await s.close()


if __name__ == "__main__":
    unittest.main()
