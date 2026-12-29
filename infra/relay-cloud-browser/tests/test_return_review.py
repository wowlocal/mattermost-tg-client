"""A fresh hand-over may be inspected before the agent continues, never blindly resumed."""
import asyncio
import json
import shutil
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from test_returns import frame, KEY, USER, SITE, ORIGIN, PHONE, TOKEN
from test_units import RC, make_cloud

PHONE_SIG = dict(host="app.example.com", path="/app", logoutAffordance=True, authGate=False,
                 loginPath=False, passwordField=False, signedOutText=False, lastAuth="ok", authFailures=0)
DEST = dict(PHONE_SIG, logoutAffordance=False, documentStart=12345)


class ReturnedPage(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.c = make_cloud()
        self.addCleanup(shutil.rmtree, Path(self.c.args.secret_file).parent)
        self.h = self.c.hold(USER, SITE)
        self.c.plugin.routes[SITE] = dict(site=SITE, state="committed", epoch=1, device=PHONE)
        self.dest = dict(DEST)
        self.seq = 0

    async def transfer(self, *, review_task=KEY, phone=PHONE_SIG, token=TOKEN, incomplete=False):
        f = frame(size=400)
        f["d"]["phoneSignature"] = phone
        self.assertEqual(self.c.accept_sync(USER, PHONE, f)["t"], "synced")
        existing = self.c.engine.open

        async def open_page(*args, **kwargs):
            es = await existing(*args, **kwargs)
            es.eval = AsyncMock(side_effect=lambda *_: dict(self.dest))
            if incomplete:
                es.seed_origin = AsyncMock(return_value={"errors": ["indexedDB"]})
            es.exec_command = AsyncMock(side_effect=lambda cmd, *_args, **_kw: {
                "ok": True, "url": es.cur, "observation": "Inbox, Account"})
            return es

        self.c.engine.open = open_page
        self.c.adopt(self.h, dict(user_id=USER, site=SITE, device=PHONE,
                     tasks=[dict(bot="bot", task="tab", url=ORIGIN + "/app")],
                     epoch=1, need=True, hide_at=(time.time() - 11) * 1000, cloud_first=True,
                     require_cloud=True, return_snapshot=token, review_task=review_task))
        with patch.object(RC.H.asyncio, "sleep", new=AsyncMock()):
            await self.c.takeover(self.h, "need")

    async def call(self, action="snapshot", **args):
        self.seq += 1
        cid = "cmd-%s" % self.seq
        await self.c.run_command(self.h, dict(id=cid, action=action, bot_user_id="bot", task="tab",
                                             args=json.dumps(args), deadline=(time.time()+30)*1000), self.h.epoch)
        return self.c.plugin.results[cid]

    async def test_missing_menu_returns_for_read_only_review_with_no_delay(self):
        await self.transfer()
        self.assertEqual(self.c.plugin.routes[SITE]["state"], "cloud")
        page = self.h.pages[KEY]
        es = page["es"]
        self.assertEqual(es.eval.await_count, 1)
        self.assertIn("review", page)
        for action in ("click", "type", "open", "navigate", "eval", "extract", "screenshot"):
            self.assertEqual((await self.call(action))["error"], "return_review_required")
        es.exec_command.assert_not_awaited()
        result = await self.call()
        self.assertEqual(result["return_review"], "inspect")
        self.assertEqual(result["observation"], "Inbox, Account")
        self.assertEqual((await self.call("click"))["error"], "return_review_required")
        ack = await self.call(accept_return=result["return_review_id"])
        self.assertEqual(ack["return_review"], "accepted")
        self.assertNotIn("review", page)
        self.assertTrue((await self.call("click"))["ok"])
        self.assertEqual([x.args[0]["action"] for x in es.exec_command.await_args_list],
                         ["snapshot", "snapshot", "click"])
        notes = [x for x in self.c.events if x.get("phase") == "review"]
        self.assertEqual([x["code"] for x in notes], ["pending", "accepted"])
        for sensitive in [result["return_review_id"], "Inbox", TOKEN, KEY, ORIGIN]:
            self.assertNotIn(sensitive, json.dumps(notes))

    async def test_receipt_must_be_current_scoped_and_unexpired(self):
        await self.transfer()
        old = await self.call(accept_return="made-up")
        self.assertEqual(old["return_review"], "inspect")
        current = await self.call()
        stale = await self.call(accept_return=old["return_review_id"])
        self.assertNotEqual(current["return_review_id"], stale["return_review_id"])
        self.assertEqual(stale["return_review"], "inspect")
        self.dest["documentStart"] += 1
        fresh = await self.call(accept_return=stale["return_review_id"])
        self.assertEqual(fresh["return_review"], "inspect")
        review = self.h.pages[KEY]["review"]
        review.pending = (*review.pending[:2], 0)
        self.assertEqual((await self.call(accept_return=fresh["return_review_id"]))["return_review"], "inspect")
        self.assertIn("review", self.h.pages[KEY])

    async def test_late_sign_in_or_cross_origin_navigation_blocks_review(self):
        await self.transfer()
        req = await self.call()
        self.dest["authGate"] = True
        result = await self.call(accept_return=req["return_review_id"])
        self.assertEqual(result["error"], "return_unverified")
        self.assertNotIn("observation", result)
        self.dest["authGate"] = False
        self.h.pages[KEY]["es"].cur = "https://other.example.com/app"
        self.assertEqual((await self.call())["error"], "return_unverified")
        self.assertIn("review", self.h.pages[KEY])

    async def test_queued_input_cannot_run_behind_review(self):
        await self.transfer()
        result = await self.call()
        es = self.h.pages[KEY]["es"]
        started, release = asyncio.Event(), asyncio.Event()

        async def delayed(*_a, **_kw):
            started.set()
            await release.wait()
            return dict(ok=True, url=es.cur, observation="Inbox")

        es.exec_command.side_effect = delayed
        ack = asyncio.create_task(self.call(accept_return=result["return_review_id"]))
        await asyncio.wait_for(started.wait(), 2)
        click = asyncio.create_task(self.call("click"))
        await asyncio.sleep(0)
        release.set()
        self.assertEqual((await ack)["return_review"], "accepted")
        self.assertEqual((await click)["error"], "return_review_required")
        self.assertEqual(es.exec_command.await_count, 2)

    async def test_late_reload_discards_unstable_observation(self):
        await self.transfer()
        es = self.h.pages[KEY]["es"]
        def reload_during_read(*_a, **_kw):
            self.dest["documentStart"] += 1
            return dict(ok=True, url=es.cur, observation="different page")
        es.exec_command.side_effect = reload_during_read
        result = await self.call()
        self.assertEqual(result["error"], "return_unverified")
        self.assertNotIn("observation", result)
        self.assertIsNone(self.h.pages[KEY]["review"].pending)

    async def test_hidden_link_is_not_a_site_refusal_for_unmatched_task(self):
        await self.transfer(review_task="bot/other")
        self.assertFalse(self.h.pages)
        self.assertEqual(self.c.plugin.routes[SITE]["failed"], "unavailable")

    async def test_real_gate_keeps_the_phone(self):
        self.dest["authGate"] = True
        await self.transfer()
        self.assertFalse(self.h.pages)
        self.assertEqual(self.c.plugin.routes[SITE]["failed"], "login_required")

    async def test_auth_failure_does_not_quarantine_the_site(self):
        self.dest["lastAuth"] = "denied"
        await self.transfer()
        self.assertFalse(self.h.pages)
        self.assertEqual(self.c.plugin.routes[SITE]["failed"], "login_required")

    async def test_unavailable_document_never_ends_review(self):
        await self.transfer()
        self.h.pages[KEY]["es"].eval.side_effect = RuntimeError("no response")
        self.assertEqual((await self.call())["error"], "return_unverified")
        self.assertEqual((await self.call("click"))["error"], "return_review_required")

    async def test_earlier_login_error_before_sign_in_does_not_hide_the_review(self):
        await self.transfer(phone=dict(PHONE_SIG, authFailures=1, lastAuth="ok"))
        self.assertIn("review", self.h.pages[KEY])

    async def test_incomplete_database_cannot_enter_review(self):
        await self.transfer(incomplete=True)
        self.assertFalse(self.h.pages)
        self.assertEqual(self.c.plugin.routes[SITE]["failed"], "unavailable")

    async def test_no_matching_receipt_no_review(self):
        await self.transfer(token="not-this-receipt")
        self.assertFalse(self.h.pages)
        self.assertFalse(self.c.engine.sessions)

    async def test_strong_evidence_is_never_an_agent_decision(self):
        for delta in (dict(authGate=True), dict(passwordField=True), dict(loginPath=True),
                      dict(signedOutText=True), dict(wall="challenge"), dict(authFailures=1),
                      dict(lastAuth="denied"), dict(host="accounts.example.com"), dict(clientReady=False)):
            es = AsyncMock()
            es.url.return_value = {"url": ORIGIN + "/app"}
            es.eval.return_value = dict(DEST, **delta)
            with self.subTest(delta=delta), patch.object(RC.H.asyncio, "sleep", new=AsyncMock()):
                result = await RC.H.check(es, PHONE_SIG, review_origin=ORIGIN)
                self.assertNotIn("review", result)
                self.assertFalse(result["signedIn"])

    async def test_verified_page_preserves_the_fast_path(self):
        self.dest["logoutAffordance"] = True
        await self.transfer()
        self.assertNotIn("review", self.h.pages[KEY])
        self.assertTrue((await self.call("click"))["ok"])


if __name__ == "__main__":
    unittest.main()
