"""State-transfer regressions. Run with python tests/test_returns.py, no live accounts or network."""
import time
import shutil
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from test_units import RC, make_cloud

SITE, ORIGIN, PHONE = "example.com", "https://app.example.com", "phone-001"
USER, KEY, TOKEN = "return-user", "bot/tab", "snapshot-attempt-01"


def frame(seq=1, key=KEY, token=TOKEN, size=282317, tab="mine"):
    d = {"url": ORIGIN + "/app", "phoneSignature": {"passwordField": False, "path": "/app"},
         "origins": {ORIGIN: {"localStorage_full": {"account": "demo"}, "sessionStorage_full": {"tab": tab},
                              "indexedDB": [{"name": "fixture", "stores": [{"name": "session", "records": [
                                  {"k": "asset", "v": "a" * size}]}]}], "cacheStorage": []}}}
    if token:
        d["returnSnapshot"] = token
    return {"site": SITE, "page": key, "full": True, "seq": seq, "d": d}


class ReturnTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.c = make_cloud()
        self.addCleanup(shutil.rmtree, Path(self.c.args.secret_file).parent)
        self.h = self.c.hold(USER, SITE)
        self.c.plugin.routes[SITE] = {"site": SITE, "state": "committed", "epoch": 1, "device": PHONE}

    def request(self, token=TOKEN, keys=(KEY,), device=PHONE):
        tasks = [dict(bot=key.split("/")[0], task=key.split("/")[1], url=ORIGIN + "/app") for key in keys]
        return dict(user_id=USER, site=SITE, device=device, tasks=tasks, epoch=1, need=True,
                    hide_at=(time.time() - 11) * 1000, cloud_first=True, require_cloud=True, return_snapshot=token)

    def send(self, f, device=PHONE):
        return self.c.accept_sync(USER, device, f)

    async def move(self, **kw):
        self.c.adopt(self.h, self.request(**kw))
        await self.c.takeover(self.h, "need")

    def test_large_databases_use_separate_budgets(self):
        self.assertEqual(self.send(frame(token=None))["t"], "synced")
        update = dict(site=SITE, page=KEY, seq=2, base=1, d={"origins": {ORIGIN: {"ls_set": {"account": "ok"}}}})
        self.assertEqual(self.send(update)["t"], "synced")
        self.assertEqual(self.send(frame(seq=3))["return_snapshot"], TOKEN)
        big = frame(seq=4, token="another-attempt", size=RC.BUDGET_TOTAL)
        self.assertEqual(self.send(big)["t"], "over_budget")
        self.assertEqual(self.c.shadow(USER, SITE).pages[KEY]["seq"], 3)
        self.assertEqual(self.c.returns[USER, SITE].token, TOKEN)

    def test_over_rate_is_atomic_and_expires(self):
        self.assertEqual(self.send(frame(token=None, size=0))["t"], "synced")
        update = dict(site=SITE, page=KEY, seq=2, base=1, d={"origins": {ORIGIN: {"ls_set": {"account": "a"*230000}}}})
        self.assertEqual(self.send(update)["t"], "synced")
        update.update(seq=3, base=2, d={"origins": {ORIGIN: {"ls_set": {"account": "b"*110000}}}})
        self.assertEqual(self.send(update)["t"], "over_budget")
        self.assertEqual(self.c.shadow(USER, SITE).origins[ORIGIN]["localStorage"]["account"][0], "a")
        with patch.object(RC, "now", return_value=time.time()+61):
            self.assertEqual(self.send(update)["t"], "synced")

    def test_unrelated_socket_cannot_continue_the_base(self):
        self.send(frame(token=None))
        inc = dict(site=SITE, page=KEY, seq=2, base=1, d={})
        self.assertEqual(self.send(inc, "other")["t"], "need_full")
        self.assertEqual(self.send(inc)["t"], "synced")

    def test_incomplete_database_is_never_an_empty_success(self):
        for field in ("idbSkipped", "nonExtractableKeys"):
            f = frame()
            f["d"]["origins"][ORIGIN][field] = True
            self.assertEqual(self.send(f)["t"], "over_budget")
        for field in ("indexedDB", "localStorage_full", "sessionStorage_full", "cacheStorage"):
            f = frame()
            del f["d"]["origins"][ORIGIN][field]
            self.assertEqual(self.send(f)["t"], "over_budget")
        self.assertNotIn((USER, SITE), self.c.returns)

    def test_exact_identity_and_single_consumption(self):
        self.send(frame())
        self.c.adopt(self.h, self.request(device="other"))
        self.assertIsNone(self.c.returned_shadow(self.h, self.h.tasks))
        self.c.adopt(self.h, self.request(token="other-token"))
        self.assertIsNone(self.c.returned_shadow(self.h, self.h.tasks))
        self.c.adopt(self.h, self.request(keys=(KEY, "bot/other")))
        self.assertIsNone(self.c.returned_shadow(self.h, self.h.tasks))
        self.c.adopt(self.h, self.request())
        self.assertIsNotNone(self.c.returned_shadow(self.h, self.h.tasks))
        self.assertIsNone(self.c.returned_shadow(self.h, self.h.tasks))

    async def test_stale_return_keeps_phone(self):
        self.send(frame())
        await self.move(token="stale-token")
        self.assertEqual(self.c.plugin.routes[SITE].get("failed"), "unavailable")
        self.assertFalse(self.h.pages)

    async def test_missing_legacy_source_keeps_phone(self):
        self.send(frame(token=None))
        await self.move(token=None, device="other")
        self.assertFalse(self.h.pages)

    def test_expired_batch(self):
        self.send(frame())
        self.c.adopt(self.h, self.request())
        self.c.prune_returns(time.time()+61)
        self.assertIsNone(self.c.returned_shadow(self.h, self.h.tasks))

    async def test_separate_same_origin_sessions_remain_distinct(self):
        for key in (KEY, "another/tab"):
            self.assertEqual(self.send(frame(key=key, tab=key))["t"], "synced")
        # A later background write cannot replace the acknowledged snapshots.
        self.send(frame(key=KEY, token=None, seq=2, size=20, tab="later"))
        await self.move(keys=(KEY, "another/tab"))
        self.assertEqual(self.h.state, "cloud")
        for key in (KEY, "another/tab"):
            self.assertEqual(self.h.pages[key]["es"].seeded[ORIGIN]["sessionStorage"], {"tab": key})

    async def test_login_on_sealed_transfer_is_tab_scoped(self):
        self.send(frame())
        check = {"signedIn": False, "requiresSignIn": True, "detail": RC.H.AUTH_SCREEN}
        with patch.object(RC.H, "check", AsyncMock(return_value=check)):
            await self.move()
        self.assertEqual(self.c.plugin.routes[SITE].get("failed"), "login_required")
        self.assertFalse(self.h.pages)

    async def test_challenge_is_still_refused_for_the_site(self):
        self.send(frame())
        with patch.object(RC.H, "check", AsyncMock(return_value={"signedIn": False, "detail": "site refused"})):
            await self.move()
        self.assertEqual(self.c.plugin.routes[SITE].get("failed"), "refused")

    async def test_failed_browser_import_never_confirms_the_owner(self):
        self.send(frame())
        factory = self.c.engine.open

        async def open_faulty(*args, **kwargs):
            es = await factory(*args, **kwargs)
            es.seed_origin = AsyncMock(return_value={"errors": ["transaction failed"]})
            return es

        self.c.engine.open = open_faulty
        await self.move()
        self.assertEqual(self.c.plugin.routes[SITE].get("failed"), "unavailable")
        self.assertFalse(self.h.pages)

    async def test_missing_cookies_or_form_restore_rejects_protected_step(self):
        es = await self.c.engine.open(None, None, None)
        es.set_cookies = AsyncMock(return_value={"failed": ["failed"]})
        bundle = {"origins": {ORIGIN: {"localStorage": {}}}}
        with patch.object(RC.H.NP, "check_url", AsyncMock(return_value=(True, None))):
            self.assertTrue((await RC.H.import_state(es, bundle, ORIGIN+"/app"))["incomplete"])
            es.set_cookies = AsyncMock(return_value={"failed": []})
            es.restore_state = AsyncMock(side_effect=RuntimeError("test"))
            self.assertTrue((await RC.H.import_state(es, bundle, ORIGIN+"/app", {"scrollY": 1}))["incomplete"])

    async def test_partial_draft_or_redirect_is_incomplete(self):
        es = await self.c.engine.open(None, None, None)
        body = {"origins": {ORIGIN: {"localStorage": {}}}}
        state = {"url": ORIGIN+"/app", "fields": [{"sel": "#memo", "kind": "textarea", "value": "draft"}]}
        with patch.object(RC.H.NP, "check_url", AsyncMock(return_value=(True, None))):
            for answer in ({"missing": 1, "fields": 0}, {"changedDocument": True, "fields": 0}, {"fields": 0}):
                es.restore_state = AsyncMock(return_value=answer)
                result = await RC.H.import_state(es, body, ORIGIN+"/app", state)
                self.assertTrue(result["incomplete"])
                es.restore_state.assert_awaited_once()
            es.restore_state = AsyncMock(return_value={"missing": 0, "fields": 1})
            self.assertFalse((await RC.H.import_state(es, body, ORIGIN+"/app", state))["incomplete"])

    async def test_handback_never_uses_an_older_spa_url(self):
        f = frame()
        f["d"]["pageState"] = {"url": ORIGIN+"/other"}
        self.assertEqual(self.send(f)["t"], "over_budget")
        f["d"]["url"] = ORIGIN+"/other"
        self.assertEqual(self.send(f)["t"], "synced")
        await self.move()
        self.assertFalse(self.h.pages)
        self.assertEqual(self.c.plugin.routes[SITE].get("failed"), "unavailable")

    async def test_early_need_then_commit_preserves_seed_and_deadline(self):
        self.c.body = AsyncMock(side_effect=lambda req: req)
        b = self.request()
        b.update(require_cloud=False, return_snapshot=None, seed_wait_ms=2500)
        await self.c.h_need(b)
        start = self.h.seed_until
        self.assertGreater(start-time.time(), 1)
        self.assertEqual(self.c.apply_seed(USER, SITE, {"epoch": 1, "cookies": []})[0], 200)
        await self.c.h_committed(b)
        self.assertEqual(start, self.h.seed_until)
        self.assertTrue(self.h.seeded)
        self.assertTrue(self.h.need)

    def test_same_path_login_and_ordinary_sign_in_link(self):
        logged_in = {"path": "/app", "passwordField": False, "loginAffordance": False}
        self.assertFalse(RC.H.generic_verdict(logged_in, {**logged_in, "authGate": True})[0])
        self.assertTrue(RC.H.generic_verdict(logged_in, {**logged_in, "loginAffordance": True})[0])
        for path in ("/a/", "/k/"):
            screen = {"host": "web.telegram.org", "path": path}
            self.assertFalse(RC.H.generic_verdict(screen, {**screen, "clientReady": False})[0])
            self.assertFalse(RC.H.generic_verdict(screen, {**screen, "clientReady": True, "authGate": True})[0])
            self.assertTrue(RC.H.generic_verdict(screen, {**screen, "clientReady": True})[0])


if __name__ == "__main__":
    unittest.main()
