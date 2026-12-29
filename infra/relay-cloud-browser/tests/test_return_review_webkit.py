"""Exercise the existing device wire, real WebKit and the agent's read-only review."""
import asyncio
import re
import tempfile
import time
import unittest

import aiohttp
from aiohttp import web

from test_service import DEVICE, SECRET, USER, FakePlugin, event, free_port, start_app, start_service, ticket, wait_health


class RealReturn(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        state = tempfile.TemporaryDirectory()
        self.addCleanup(state.cleanup)
        sport, port, plugin_port = free_port(), free_port(), free_port()
        self.plugin = FakePlugin()
        self.base = f"http://127.0.0.1:{port}"
        self.origin = f"http://127.0.0.1:{sport}"
        self.host = f"127.0.0.1:{sport}"
        self.headers = {"X-Relay-Cloud-Secret": SECRET}
        self.site = "127.0.0.1"
        self.loads = 0

        async def route(req):
            self.loads += 1
            if req.cookies.get("sid") == "fixture":
                # A SPA whose account menu is only mounted after opening it.
                html = """<h1>Mailbox</h1><p id=user></p><button id=mark
                onclick="this.textContent='Marked'">Mark as read</button>
                <script>document.getElementById('user').textContent =
                    localStorage.account + ' ' + sessionStorage.tab;
                </script>"""
            else:
                html = "<h1>Sign in</h1><button>Sign in with QR Code</button>"
            return web.Response(text="<!doctype html><title>Review</title><body>" + html + "</body>",
                                content_type="text/html")
        app = web.Application()
        app.router.add_get("/app", route)
        for service, p in ((app, sport), (self.plugin.app(), plugin_port)):
            runner = await start_app(service, p)
            self.addAsyncCleanup(runner.cleanup)
        worker = start_service("webkit", port, plugin_port, state.name)
        def stop():
            worker.terminate()
            worker.wait(timeout=15)
        self.addCleanup(stop)
        self.assertTrue((await wait_health(port))["ok"])
        self.http = aiohttp.ClientSession()
        self.addAsyncCleanup(self.http.close)
        self.socket = await self.http.ws_connect(f"{self.base}/v1/devices/ws?ticket={ticket()}")
        self.addAsyncCleanup(self.socket.close)

    async def transfer(self, signed_in):
        url = self.origin + "/app"
        proof = "scoped-qa-112233"
        sig = dict(host=self.host, path="/app", logoutAffordance=True, loginAffordance=False,
                   passwordField=False, loginPath=False, signedOutText=False, authGate=False)
        session = dict(key="sid|127.0.0.1|/", name="sid", value="fixture" if signed_in else "expired",
                       domain=self.site, path="/", hostOnly=True, httpOnly=True, secure=False, session=True)
        data = dict(url=url, returnSnapshot=proof, phoneSignature=sig, cookies_up=[session],
                    pageState=dict(url=url, scrollY=0), origins={self.origin: {
                        "localStorage_full": {"account": "Demo"}, "sessionStorage_full": {"tab": "Inbox"},
                        "indexedDB": [], "cacheStorage": []}})
        await self.socket.send_json(dict(t="sync", site=self.site, page="bot1/t1", seq=1, full=True, d=data))
        receipt = await self.socket.receive_json(timeout=5)
        self.assertEqual(receipt["t"], "synced", receipt)
        self.assertEqual(receipt["return_snapshot"], proof)
        self.plugin.routes[self.site] = dict(state="committed", device=DEVICE, epoch=1)
        # Match the production immediate commit (cloud_routes.go). A normal
        # background commit would instead wait ten seconds after hiding.
        body = dict(user_id=USER, site=self.site, epoch=1, device=DEVICE, need=True, hide_at=time.time()*1000-10000,
                    cloud_first=True, require_cloud=True, return_snapshot=proof, review_task="bot1/t1",
                    tasks=[dict(bot="bot1", task="t1", url=url)])
        start = time.monotonic()
        async with self.http.post(self.base + "/v1/committed", json=body, headers=self.headers) as reply:
            self.assertLess(reply.status, 300)
        while time.monotonic() - start < 25:
            route = self.plugin.routes[self.site]
            if route["state"] in ("phone", "cloud"):
                print("return:", route["state"], route.get("failed"), "after", round(time.monotonic()-start, 2), "s")
                return route
            await asyncio.sleep(.05)
        self.fail("no worker decision")

    async def command(self, action, **args):
        e = event(action, **args)
        payload = dict(user_id=USER, site=self.site, epoch=self.plugin.routes[self.site]["epoch"], command=e)
        async with self.http.post(self.base+"/v1/commands", json=payload, headers=self.headers) as reply:
            self.assertEqual(reply.status, 202)
        for _ in range(300):
            if e["id"] in self.plugin.results:
                return self.plugin.results[e["id"]]
            await asyncio.sleep(.05)
        self.fail("no response for " + action)

    async def test_unmounted_menu_original_session_and_exact_tab(self):
        self.assertEqual((await self.transfer(True))["state"], "cloud")
        self.assertEqual((await self.command("click", index=0))["error"], "return_review_required")
        first = await self.command("snapshot", structured=True)
        self.assertEqual(first.get("return_review"), "inspect", first)
        self.assertIn("Demo Inbox", first["observation"])
        self.assertIn("Mark as read", first["observation"])
        self.assertTrue(first["observation_data"]["elements"])
        retry = await self.command("snapshot", accept_return="wrong-review")
        self.assertEqual(retry.get("return_review"), "inspect")
        self.assertEqual((await self.command("click", index=0))["error"], "return_review_required")
        reviewed = await self.command("snapshot", accept_return=retry["return_review_id"])
        self.assertEqual(reviewed.get("return_review"), "accepted", reviewed)
        i = re.search(r"\[(\d+)\]<button>Mark as read</button>", reviewed["observation"])
        self.assertIsNotNone(i)
        result = await self.command("click", index=int(i.group(1)))
        self.assertTrue(result["ok"])
        self.assertIn("Marked", result["observation"])
        self.assertEqual(self.loads, 1, "review must never navigate again")

    async def test_same_path_qr_screen_is_not_returned_to_agent(self):
        route = await self.transfer(False)
        self.assertEqual((route["state"], route["failed"]), ("phone", "login_required"))
        self.assertFalse(self.plugin.acks)
        self.assertEqual(self.loads, 1)


if __name__ == "__main__":
    unittest.main()
