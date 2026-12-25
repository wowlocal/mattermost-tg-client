"""State-transfer regressions. Run with python tests/test_returns.py, no live accounts or network."""
import asyncio
import base64
import json
from types import SimpleNamespace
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

    @staticmethod
    def chunks(payload):
        raw = json.dumps(dict(payload, t="sync"), ensure_ascii=False).encode()
        return [dict(t="sync_part", site=SITE, page=KEY, return_snapshot=TOKEN, seq=payload["seq"],
                     total=len(raw), offset=i, chunk=base64.b64encode(raw[i:i + RC.RETURN_CHUNK]).decode())
                for i in range(0, len(raw), RC.RETURN_CHUNK)]

    async def test_attempt_correlation_contains_only_counts_and_fixed_codes(self):
        self.assertEqual(RC.transfer_tag("fresh-attempt-01"), "353b932d31250acc")
        self.assertIsNone(RC.transfer_tag("https://example.invalid/a"))
        self.assertIsNone(RC.transfer_tag(None))
        self.assertEqual(RC.return_reason("details with arbitrary page data"), "unknown")
        self.assertEqual(RC.return_reason("the cloud landed on a sign-in path (/private)"), "sign_in")
        self.assertEqual(RC.return_reason("page changed during transfer"), "page_changed")
        self.assertEqual(RC.return_reason("required page state was not fully imported"), "incomplete")
        self.assertEqual(RC.return_reason("the cloud page's own API calls got 1 401/403 answers"), "api_auth_error")
        ws = SimpleNamespace(closed=False)
        parts = self.chunks(frame(size=2_200_000))
        tag = RC.transfer_tag(TOKEN)
        await self.c.accept_part(USER, PHONE, ws, parts[0])
        self.c.discard_uploads(ws)
        self.assertEqual([x.get("code") for x in self.c.events], ["progress", "socket_closed"])
        self.assertEqual(self.c.events[-1]["received"], RC.RETURN_CHUNK)
        self.assertEqual(self.c.events[-1]["bytes"], parts[0]["total"])
        await self.c.accept_part(USER, PHONE, ws, parts[1])
        self.assertEqual(self.c.events[-1]["code"], "sequence")
        for part in parts:
            result = await self.c.accept_part(USER, PHONE, ws, part)
        self.assertEqual(result["t"], "synced")
        self.assertEqual(self.c.events[-1]["kind"], "return_synced")
        self.c.prune_returns(time.time() + 200)
        self.assertEqual(self.c.events[-1]["code"], "expired")
        for event in self.c.events:
            self.assertEqual(event["attempt"], tag)
            self.assertFalse({"detail", "url", "site", "device", "page", "chunk", "token", "return_snapshot"} & set(event))
            for sensitive in [TOKEN, KEY, PHONE, ORIGIN]:
                self.assertNotIn(sensitive, json.dumps(event))

    async def test_outcome_tags_are_separate_from_site_events(self):
        self.assertEqual(self.send(frame())["t"], "synced")
        await self.move()
        outcomes = [ev for ev in self.c.events if ev.get("attempt")]
        self.assertTrue(any(ev.get("phase") == "owner" and ev["code"] == "confirmed" for ev in outcomes))
        for ev in outcomes:
            self.assertFalse({"detail", "site", "url", "page", "task", "device", "token"} & set(ev))
            self.assertNotIn(TOKEN, json.dumps(ev))

    async def test_return_is_not_a_background_delta(self):
        ws = SimpleNamespace(closed=False)
        f = frame(size=2_200_000)
        f["d"]["origins"][ORIGIN]["sessionStorage_full"]["note"] = "界" * 250000
        parts = self.chunks(f)
        self.assertGreater(len(parts), 4)
        for part in parts[:-1]:
            result = await self.c.accept_part(USER, PHONE, ws, part)
            self.assertEqual(result["t"], "synced_part")
            self.assertEqual(result["received"], part["offset"] + RC.RETURN_CHUNK)
            self.assertNotIn((USER, SITE), self.c.returns)
        done = await self.c.accept_part(USER, PHONE, ws, parts[-1])
        self.assertEqual((done["t"], done["return_snapshot"]), ("synced", TOKEN))
        self.assertFalse(self.c.uploads)
        self.assertNotIn(ORIGIN, self.c.shadow(USER, SITE).origins)
        self.c.adopt(self.h, self.request())
        staged = self.c.returned_shadow(self.h, self.h.tasks)
        state = staged.origins[ORIGIN]
        self.assertEqual(state["sessionStorage"]["note"], "界" * 250000)
        self.assertEqual(state["indexedDB"][0]["stores"][0]["records"][0]["v"], "a" * 2_200_000)
        self.assertFalse(staged.over_budget)
        self.assertIsNone(self.c.returned_shadow(self.h, self.h.tasks))

    async def test_parts_are_ordered_per_attempt_device_and_socket(self):
        ws, another = SimpleNamespace(closed=False), SimpleNamespace(closed=False)
        parts = self.chunks(frame(size=1_250_000))
        async def send(p, socket=ws, user=USER, device=PHONE):
            return (await self.c.accept_part(user, device, socket, p))["t"]
        self.assertEqual(await send(parts[0]), "synced_part")
        for delta in (dict(seq=9), dict(return_snapshot="other-key"), dict(page="bot/other"),
                      dict(total=parts[1]["total"] + 1), dict(chunk="!"), dict(offset=-1)):
            self.assertEqual(await send(dict(parts[1], **delta)), "over_budget")
        self.assertEqual(await send(parts[1], another), "over_budget")
        self.assertEqual(await send(parts[1], user="unrelated"), "over_budget")
        self.assertEqual(await send(parts[1], device="other"), "over_budget")
        self.assertEqual(await send(parts[-1]), "over_budget")
        self.assertEqual(await send(parts[0]), "over_budget")
        self.assertEqual(await send(parts[1]), "synced_part")
        self.c.discard_uploads(ws)
        self.assertEqual(await send(parts[-1]), "over_budget")
        self.assertFalse(self.c.returns)
        self.assertFalse(self.c.uploads)

    async def test_upload_expires_and_cannot_relabel_another_frame(self):
        ws = SimpleNamespace(closed=False)
        parts = self.chunks(frame(size=1_250_000))
        await self.c.accept_part(USER, PHONE, ws, parts[0])
        self.c.prune_returns(RC.now() + RC.RETURN_IDLE + 1)
        self.assertFalse(self.c.uploads)
        with patch.object(RC, "RETURN_POOL_LIMIT", RC.RETURN_CHUNK):
            r = await self.c.accept_part(USER, PHONE, ws, parts[0])
            self.assertEqual(r["detail"], "return capacity")
        for change in (dict(key="bot/other"), dict(token=None), dict(token="different-token")):
            for part in self.chunks(frame(size=650000, **change)):
                r = await self.c.accept_part(USER, PHONE, ws, part)
            self.assertEqual(r["t"], "over_budget")
        self.assertFalse(self.c.returns)
        self.assertFalse(self.c.uploads)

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

    async def test_only_exact_origin_and_same_account_get_persistent_storage(self):
        shared = {"localStorage": {"member": "demo"}, "indexedDB": [{"name": "sample"}]}
        state = dict(shared, sessionStorage={"tab": "private"}, pageState={"fields": ["draft"]})
        saved = {"origins": {ORIGIN: state}, "pages": [{"url": ORIGIN + "/old", "bot": "bot"}]}
        cookies = [{"name": "test", "domain": "app.example.com", "value": "same"}]
        jar = dict(saved, cookies=cookies, gen=7, origin_bots=self.c.origin_bots(saved))
        self.c.store.put("jar", USER, SITE, jar)
        disk = self.c.store.get("jar", USER, SITE)
        self.assertIsNone(self.c.store.get("jar", "different-user", SITE))
        prime = AsyncMock(return_value={"errors": []})
        es = SimpleNamespace(prime_origin=prime)
        task = {"url": ORIGIN + "/new", "bot": "bot"}
        await self.c.prime_fresh(es, self.h, task, disk, cookies)
        prime.assert_awaited_once_with(ORIGIN, shared)
        prime.reset_mock()
        for other in (dict(task, bot="another"), dict(task, url="https://other.example.com/"),
                      dict(task, url="https://app.example.com:8443/"), dict(task, url="http://app.example.com/")):
            await self.c.prime_fresh(es, self.h, other, disk, cookies)
        for different in ([], [dict(cookies[0], value="switched")]):
            await self.c.prime_fresh(es, self.h, task, disk, different)
        await self.c.prime_fresh(es, self.h, task, dict(disk, origin_bots={}), cookies)
        self.c.adopt(self.h, dict(self.request(), require_cloud=False))
        self.c.apply_seed(USER, SITE, {"epoch": 1, "cookies": [], "applied_gen": 7})
        await self.c.prime_fresh(es, self.h, task, disk, cookies)
        prime.assert_not_awaited()
        saved["pages"].append(dict(saved["pages"][0], bot="another"))
        self.assertEqual(self.c.origin_bots(saved), {})

    async def test_fresh_open_primes_shared_data_without_consuming_the_link(self):
        url = ORIGIN + "/once"
        self.c.store.put("jar", USER, SITE, {"cookies": [], "gen": 7, "origin_bots": {ORIGIN: "bot"},
                         "origins": {ORIGIN: {"localStorage": {"login": "active"}, "sessionStorage": {"note": "draft"}}}})
        open_page = self.c.engine.open
        async def make_page(*args, **kwargs):
            es = await open_page(*args, **kwargs)
            es.prime_origin = AsyncMock(return_value={})
            return es
        self.c.engine.open = make_page
        self.c.adopt(self.h, dict(epoch=1, cloud_first=True, fresh=[KEY],
                                  tasks=[dict(bot="bot", task="tab", url=url)]))
        await self.c.takeover(self.h, "need")
        es = self.h.pages[KEY]["es"]
        es.prime_origin.assert_awaited_once_with(ORIGIN, {"localStorage": {"login": "active"}})
        self.assertFalse(getattr(es, "gotos", []))
        self.assertEqual(len([v for v in self.c.events if v.get("kind") == "origin_restored"]), 1)

    async def test_transport_failure_is_not_a_sign_in_refusal(self):
        self.send(frame())
        with patch.object(RC.H, "import_state", AsyncMock(return_value={"nav": {"status": "error Error"}, "incomplete": True})):
            await self.move()
        self.assertEqual(self.c.plugin.routes[SITE].get("failed"), "unavailable")
        self.assertFalse(self.h.pages)
        self.assertTrue(any(e.get("detail") == "navigation not confirmed" for e in self.c.events))

    async def test_unloaded_tab_does_not_replace_a_saved_login_even_on_restart(self):
        original = {"cookies": [], "origins": {ORIGIN: {"localStorage": {"member": "demo"}}},
                    "origin_bots": {ORIGIN: "bot"}, "gen": 7}
        self.c.store.put("jar", USER, SITE, original)
        real_open = self.c.engine.open
        async def open_blank(*args, **kwargs):
            es = await real_open(*args, **kwargs)
            es.cur = "about:blank"
            return es
        self.c.engine.open = open_blank
        self.c.adopt(self.h, dict(epoch=1, cloud_first=True, fresh=[KEY],
                                  tasks=[dict(bot="bot", task="tab", url=ORIGIN + "/app")]))
        await self.c.takeover(self.h, "need")
        ck = self.c.store.get("ckpt", USER, SITE)
        self.assertEqual(ck["pages"][KEY]["url"], "about:blank")
        await self.c.give_back(self.h, "idle_end")
        self.assertEqual(self.c.store.get("jar", USER, SITE), original)
        await self.c.give_back_checkpoint(USER, SITE, ck)
        self.assertEqual(self.c.store.get("jar", USER, SITE), original)

    async def test_new_phone_capture_wins_even_with_no_cookies(self):
        jar = {"cookies": [], "origins": {ORIGIN: {"localStorage": {"member": "old"}}},
               "origin_bots": {ORIGIN: "bot"}, "gen": 7}
        self.c.store.put("jar", USER, SITE, jar)
        prime = AsyncMock(return_value={})
        es = SimpleNamespace(prime_origin=prime)
        task = {"url": ORIGIN + "/app", "bot": "bot"}
        fresh = frame(token=None, size=1)
        self.send(fresh)
        await self.c.prime_fresh(es, self.h, task, jar, [])
        self.assertEqual(prime.await_args.args[1]["localStorage"], {"account": "demo"})
        prime.reset_mock()
        fresh["seq"] += 1
        fresh["d"]["origins"][ORIGIN].update(localStorage_full={}, indexedDB=[])
        self.send(fresh)
        await self.c.prime_fresh(es, self.h, task, jar, [])
        prime.assert_not_awaited()
        self.c.shadows.clear()
        disk = self.c.store.get("jar", USER, SITE)
        self.assertNotIn(ORIGIN, disk["origins"])
        await self.c.prime_fresh(es, self.h, task, disk, [])
        prime.assert_not_awaited()
        self.send(frame(key="another/tab", token=None, size=1))
        await self.c.prime_fresh(es, self.h, task, jar, [])
        prime.assert_not_awaited()

    async def test_joining_a_live_origin_uses_current_login_but_no_draft(self):
        self.send(frame(size=4))
        await self.move()
        source = self.h.pages[KEY]["es"]
        source.ls = {"login": "fresh"}
        source.page_state = {"fields": ["private"]}
        real = source.dump
        async def capture(opts=None):
            data = await real(opts)
            return dict(data, indexedDB=[{"name": "current"}], sessionStorage={"private": "a"})
        source.dump = capture
        open_page = self.c.engine.open
        async def opener(*args, **kw):
            es = await open_page(*args, **kw)
            es.prime_origin = AsyncMock(return_value={})
            return es
        self.c.engine.open = opener
        for bot, url, key, expected in (("bot", ORIGIN + "/app", "two", True),
                ("other", ORIGIN + "/app", "another", False),
                ("bot", "https://other.example.com/app", "three", False)):
            cid = "open-" + key
            await self.c.run_command(self.h, {"id": cid, "task": key, "bot_user_id": bot, "action": "open",
                    "args": json.dumps({"url": url}), "deadline": (time.time()+30)*1000}, self.h.epoch)
            self.assertTrue(self.c.plugin.results[cid]["ok"])
            target = self.h.pages[bot + "/" + key]["es"]
            if expected:
                target.prime_origin.assert_awaited_once_with(ORIGIN, {"localStorage": {"login": "fresh"}, "indexedDB": [{"name": "current"}]})
            else:
                target.prime_origin.assert_not_awaited()

    async def test_redirect_during_capture_cannot_move_a_different_origin(self):
        es = await self.c.engine.open(None, None, lambda _: None)
        es.cur = ORIGIN + "/before"
        async def redirect():
            es.cur = "https://different.example.net/private"
            return []
        es.cookies = redirect
        with self.assertRaises(RuntimeError):
            await RC.H.export_state(es, SITE)
        es.cur = ORIGIN + "/after"
        es.cookies = AsyncMock(return_value=[])
        es.dump = AsyncMock(return_value={"pageState": {"url": "https://other.example.net/private"}})
        with self.assertRaises(RuntimeError):
            await RC.H.export_state(es, SITE)

    async def test_database_and_cache_deletions_change_checkpoint(self):
        self.send(frame(size=1))
        await self.move()
        es = self.h.pages[KEY]["es"]
        for field in ("indexedDB", "cacheStorage"):
            for value in ([{"name": "signed-in"}], []):
                es.dump = AsyncMock(return_value={"pageState": {"url": es.cur}, field: value})
                await self.c.checkpoint(self.h, KEY)
                self.assertEqual(self.c.store.get("ckpt", USER, SITE)["origins"][ORIGIN][field], value)

    async def test_slow_second_tab_extends_only_its_matching_batch(self):
        start = time.time()
        ws = SimpleNamespace(closed=False)
        with patch.object(RC, "now", return_value=start):
            self.send(frame(key="bot/first", size=50))
        parts = self.chunks(frame(size=2_200_000))
        for index, part in enumerate(parts):
            with patch.object(RC, "now", return_value=start + 18 * (index + 1)):
                result = await self.c.accept_part(USER, PHONE, ws, part)
        self.assertEqual(result["t"], "synced")
        self.assertEqual(set(self.c.returns[USER, SITE].data), {"bot/first", KEY})
        self.assertLessEqual(self.c.returns[USER, SITE].expires, start + 150)
        self.c.prune_returns(start + 151)
        self.assertFalse(self.c.returns)

    async def test_abandoned_attempt_does_not_charge_same_device_twice(self):
        ws = SimpleNamespace(closed=False)
        self.send(frame(token="abandoned", size=650000))
        parts = self.chunks(frame(size=650000))
        with patch.object(RC, "RETURN_BATCH_LIMIT", 800000):
            other = await self.c.accept_part(USER, "different", ws, parts[0])
            self.assertEqual(other["detail"], "return capacity")
            for part in parts:
                result = await self.c.accept_part(USER, PHONE, ws, part)
            self.assertEqual(result["t"], "synced")
            self.assertEqual(self.c.returns[USER, SITE].token, TOKEN)

    def test_return_mailbox_respects_the_actual_utf8_transport_size(self):
        raw = "я" * (9 * 1024 * 1024)
        page = {"url": ORIGIN + "/app", "pageState": {"fields": [raw]}, "sessionStorage": {"cart": "one"}}
        origin = {"pageState": page["pageState"], "sessionStorage": page["sessionStorage"], "indexedDB": [raw]}
        body = RC.mailbox_bytes({"pages": [page], "origins": {ORIGIN: origin}})
        self.assertLess(len(body), 48 << 20)
        decoded = json.loads(body)
        self.assertEqual(decoded["pages"], [page])
        self.assertEqual(decoded["origins"][ORIGIN]["indexedDB"], [raw])

    async def test_authoritative_empty_cookie_set_survives_reopen(self):
        cookie = {"name": "sid", "value": "old", "domain": ".example.com"}
        self.c.store.put("jar", USER, SITE, {"cookies": [cookie], "gen": 7,
                         "origins": {ORIGIN: {"localStorage": {"member": "old"}}},
                         "origin_bots": {ORIGIN: "bot"}})
        self.c.adopt(self.h, dict(epoch=1, cloud_first=True, fresh=[KEY],
                                  tasks=[dict(bot="bot", task="tab", url=ORIGIN + "/app")]))
        self.c.apply_seed(USER, SITE, {"epoch": 1, "cookies": [], "applied_gen": 7})
        await self.c.takeover(self.h, "need")
        es = self.h.pages[KEY]["es"]
        self.assertEqual(await es.cookies(), [])
        saved = self.c.store.get("jar", USER, SITE)
        self.assertFalse(saved["cookies"])
        self.assertFalse(saved["origins"])
        await self.c.give_back(self.h, "task_end")
        self.c.shadows.clear()
        self.c.adopt(self.h, dict(epoch=4))
        self.c.apply_seed(USER, SITE, {"epoch": 4, "cookies": [cookie], "applied_gen": 2})
        self.assertFalse(self.c.shadow(USER, SITE).cookies)

    async def test_expired_auxiliary_cookie_cannot_hide_a_good_database(self):
        expired = {"name": "short", "value": "old", "domain": ".example.com", "expires": time.time() - 3}
        self.c.store.put("jar", USER, SITE, {"cookies": [expired], "gen": 7, "origin_bots": {ORIGIN: "bot"},
                         "origins": {ORIGIN: {"indexedDB": [{"name": "account"}]}}})
        es = await self.c.engine.open(None, None, lambda _: None)
        es.prime_origin = AsyncMock(return_value={})
        self.c.engine.open = AsyncMock(return_value=es)
        self.c.adopt(self.h, dict(epoch=1, cloud_first=True, fresh=[KEY],
                                  tasks=[dict(bot="bot", task="tab", url=ORIGIN + "/app")]))
        await self.c.takeover(self.h, "need")
        self.assertEqual(await es.cookies(), [])
        es.prime_origin.assert_awaited_once_with(ORIGIN, {"indexedDB": [{"name": "account"}]})

    async def test_rejected_unexpired_cookie_cannot_turn_into_a_guest_tab(self):
        cookie = {"name": "sid", "value": "active", "domain": ".example.com"}
        self.c.store.put("jar", USER, SITE, {"cookies": [cookie], "gen": 9})
        es = await self.c.engine.open(None, None, lambda _: None)
        es.set_cookies = AsyncMock(return_value={"failed": [{"why": "rejected"}]})
        self.c.engine.open = AsyncMock(return_value=es)
        self.c.adopt(self.h, dict(epoch=1, cloud_first=True, fresh=[KEY],
                                  tasks=[dict(bot="bot", task="tab", url=ORIGIN + "/app")]))
        await self.c.takeover(self.h, "need")
        self.assertFalse(self.h.pages)
        self.assertEqual(self.c.store.get("jar", USER, SITE)["gen"], 9)

    async def test_new_cookie_only_update_invalidates_storage_on_other_origin_and_other_device(self):
        for device in (PHONE, "another-device"):
            with self.subTest(device=device):
                cookie = {"name": "sid", "value": "account-x", "domain": ".example.com"}
                f = frame(seq=1, token=None, size=1)
                f["d"]["cookies_up"] = [cookie]
                self.send(f)
                es = SimpleNamespace(prime_origin=AsyncMock(return_value={}))
                task = {"url": ORIGIN + "/app", "bot": "bot"}
                await self.c.prime_fresh(es, self.h, task, {}, [cookie])
                es.prime_origin.assert_awaited_once()
                es.prime_origin.reset_mock()
                other = frame(seq=2, key="other/tab", token=None, size=1)
                dest = "https://login.example.com"
                other["d"]["origins"] = {dest: other["d"]["origins"][ORIGIN]}
                other["d"]["url"] = dest + "/before"
                fresh = dict(cookie, value="account-y" if device == PHONE else "account-x")
                other["d"]["cookies_up"] = [fresh]
                self.send(other, device)
                await self.c.prime_fresh(es, self.h, task, {}, [fresh])
                es.prime_origin.assert_not_awaited()

    async def test_logout_in_second_tab_survives_its_close_and_reading_the_first_tab(self):
        self.send(frame(size=2))
        await self.move()
        old = self.h.pages[KEY]["es"]
        old.ls = {"login": "member-x"}
        await self.c.checkpoint(self.h, KEY)
        async def open_tab(key):
            page = await factory(None, None, lambda _: None)
            page.cur = ORIGIN + "/app"
            async def prime(origin, data):
                page.ls = dict(data.get("localStorage") or {})
                return {}
            page.prime_origin = prime
            self.c.engine.open = AsyncMock(return_value=page)
            await self.c.run_command(self.h, {"id": key, "task": key, "bot_user_id": "bot", "action": "open",
                    "args": json.dumps({"url": page.cur}), "deadline": (time.time()+30)*1000}, self.h.epoch)
            self.assertTrue(self.c.plugin.results[key]["ok"])
            return page
        factory = self.c.engine.open
        second = await open_tab("second")
        self.assertEqual(second.ls, old.ls)
        old_dump = old.dump
        async def cache_only(opts):
            return dict(await old_dump(opts), cacheStorage=[{"name": "new-asset"}])
        old.dump = cache_only
        await self.c.checkpoint(self.h, KEY)
        self.assertFalse(self.c.stale_tab(self.h, "bot/second", self.h.pages["bot/second"]))
        second.ls.clear()
        await self.c.checkpoint(self.h, "bot/second")
        self.assertTrue(self.c.stale_tab(self.h, KEY, self.h.pages[KEY]))
        await self.c.run_command(self.h, {"id": "stale-click", "task": "tab", "bot_user_id": "bot",
                                 "action": "click", "deadline": (time.time()+30)*1000}, self.h.epoch)
        self.assertNotIn("stale-click", old.ran)
        self.assertEqual(self.c.plugin.results["stale-click"]["error"], "session_changed")
        await self.c.close_page(self.h, "bot/second", keep=True)
        await self.c.checkpoint(self.h, KEY)
        fresh = await open_tab("third")
        self.assertEqual(fresh.ls, {})
        await self.c.close_page(self.h, "bot/third", keep=True)
        await self.c.close_page(self.h, KEY, keep=True)
        await self.c.give_back(self.h, "task_end")
        self.assertFalse(self.c.store.get("jar", USER, SITE)["origins"][ORIGIN].get("localStorage"))

    async def test_stop_and_cancel_during_bootstrap_prevent_navigation(self):
        self.send(frame(size=1))
        await self.move()
        self.h.pages[KEY]["es"].ls = {"account": "member"}
        factory = self.c.engine.open
        for action in ("stop", "cancel"):
            entered = asyncio.Event()
            finish = asyncio.Event()
            async def prime(origin, data):
                entered.set()
                await finish.wait()
                return {}
            es = await factory(None, None, lambda _: None)
            es.prime_origin = prime
            self.c.engine.open = AsyncMock(return_value=es)
            cmd = {"id": action, "task": "second", "bot_user_id": "bot", "action": "open",
                   "args": json.dumps({"url": ORIGIN + "/new"}), "deadline": (time.time() + 30)*1000}
            running = asyncio.create_task(self.c.run_command(self.h, cmd, self.h.epoch))
            await asyncio.wait_for(entered.wait(), 4)
            self.c.body = AsyncMock(return_value={"user_id": USER, "site": SITE, "task": "second", "bot": "bot"})
            req = SimpleNamespace(match_info={"id": action})
            if action == "stop":
                await self.c.h_stop(req)
            else:
                await self.c.h_cancel(req)
            finish.set()
            await running
            self.assertFalse(es.ran)
            self.assertTrue(es.closed)
            self.assertFalse(self.h.preparing)
            self.assertNotIn("bot/second", self.h.pages)
            self.assertEqual(self.c.plugin.results[action]["error"], "stopped" if action == "stop" else "cancelled")

    async def test_cookie_deletion_reaches_disk_when_warm_shadow_already_empty(self):
        cookie = {"name": "sid", "value": "old", "domain": ".example.com"}
        self.c.store.put("jar", USER, SITE, {"cookies": [cookie], "gen": 7,
                         "origins": {ORIGIN: {"localStorage": {"member": "old"}}}, "origin_bots": {ORIGIN: "bot"}})
        self.send(frame(token=None, size=1))
        self.c.adopt(self.h, dict(epoch=1, cloud_first=True, fresh=[KEY],
                                  tasks=[dict(bot="bot", task="tab", url=ORIGIN + "/app")]))
        self.c.apply_seed(USER, SITE, {"epoch": 1, "cookies": [], "applied_gen": 7})
        self.assertEqual(self.c.store.get("jar", USER, SITE)["cookies"], [])
        self.c.shadows.clear()
        self.c.adopt(self.h, dict(epoch=2, cloud_first=True, fresh=[KEY],
                                  tasks=[dict(bot="bot", task="tab", url=ORIGIN + "/app")]))
        self.c.plugin.routes[SITE]["epoch"] = 2
        await self.c.takeover(self.h, "need")
        self.assertEqual(await self.h.pages[KEY]["es"].cookies(), [])

    async def test_changed_login_scrubs_other_tab_draft_before_crash(self):
        self.send(frame(size=2))
        await self.move()
        old = self.h.pages[KEY]["es"]
        old.page_state = {"fields": ["previous-account"]}
        await old.set_cookies([{"name": "sid", "value": "account-x", "domain": ".example.com"}])
        async def copy(opts):
            return {"pageState": dict(old.page_state, url=old.cur), "sessionStorage": {"scope": "A"},
                    "localStorage": {"member": "A"}}
        old.dump = copy
        await self.c.checkpoint(self.h, KEY)
        self.assertTrue(self.c.store.get("ckpt", USER, SITE)["cookies"])
        origin = self.h.origin_versions["bot", ORIGIN]
        other = await self.c.engine.open(None, None, lambda _: None)
        other.cur = ORIGIN + "/new"
        other.ls.update(member="B")
        self.h.pages["bot/second"] = {"es": other, "origin_versions": {ORIGIN: origin["revision"]}}
        await self.c.checkpoint(self.h, "bot/second")
        ck = self.c.store.get("ckpt", USER, SITE)
        self.assertEqual(ck["cookies"], {})
        self.assertIsNone(ck["pages"][KEY]["pageState"])
        self.assertFalse(ck["pages"][KEY]["sessionStorage"])
        await self.c.give_back_checkpoint(USER, SITE, ck)
        mail = self.c.store.get("mail", USER, SITE)
        self.assertNotIn("previous-account", json.dumps(mail))
        self.assertFalse(mail["cookies"])
        self.assertFalse(self.c.store.get("jar", USER, SITE)["cookies"])
        self.assertEqual(mail["origins"][ORIGIN]["localStorage"], {"member": "B"})
        self.assertNotIn(KEY, self.c.store.get("jar", USER, SITE)["restart"]["pages"])

    async def test_compatible_cookie_addition_keeps_each_tabs_own_draft(self):
        self.send(frame(size=2))
        await self.move()
        old = self.h.pages[KEY]["es"]
        sid = {"name": "sid", "value": "current", "domain": ".example.com"}
        await old.set_cookies([sid])
        old.dump = AsyncMock(return_value={"pageState": {"fields": ["first"], "url": old.cur},
                                           "localStorage": {}, "sessionStorage": {"note": "draft-a"}})
        await self.c.checkpoint(self.h, KEY)
        other = await self.c.engine.open(None, None, lambda _: None)
        other.cur = ORIGIN + "/other"
        other.dump = AsyncMock(return_value={"pageState": {"fields": ["second"], "url": other.cur},
                                             "localStorage": {}, "sessionStorage": {"note": "draft-b"}})
        await other.set_cookies([sid, dict(sid, name="pref", value="dark")])
        version = self.h.origin_versions["bot", ORIGIN]["revision"]
        self.h.pages["bot/second"] = {"es": other, "origin_versions": {ORIGIN: version}}
        await self.c.checkpoint(self.h, "bot/second")
        self.assertFalse(self.c.stale_tab(self.h, KEY, self.h.pages[KEY]))
        final = await self.c.final_state(self.h)
        pages = {p["task"]: p for p in final["pages"]}
        self.assertEqual(pages["tab"]["pageState"]["fields"], ["first"])
        self.assertEqual(pages["tab"]["sessionStorage"]["note"], "draft-a")
        self.assertEqual(pages["second"]["sessionStorage"]["note"], "draft-b")
        self.assertIn("pref", {c["name"] for c in final["cookies"]})

    async def test_first_checkpoint_of_pair_preserves_both_drafts(self):
        for key in (KEY, "bot/second"):
            f = frame(key=key, size=1, tab=key)
            f["d"]["cookies_up"] = [{"name": "sid", "value": "same", "domain": ".example.com"}]
            self.assertEqual(self.send(f)["t"], "synced")
        factory = self.c.engine.open
        opened = []
        async def open_tab(*args, **kwargs):
            es = await factory(*args, **kwargs)
            label = str(len(opened))
            if opened:
                await es.set_cookies([{"name": "pref", "value": "dark", "domain": "app.example.com"}])
            es.dump = AsyncMock(return_value={"pageState": {"fields": [label], "url": ORIGIN + "/app"},
                                               "localStorage": {}, "sessionStorage": {"note": label}})
            opened.append(es)
            return es
        self.c.engine.open = open_tab
        await self.move(keys=(KEY, "bot/second"))
        self.assertEqual(self.h.state, "cloud")
        ck = self.c.store.get("ckpt", USER, SITE)
        for n, key in enumerate((KEY, "bot/second")):
            self.assertEqual(ck["pages"][key]["sessionStorage"], {"note": str(n)})
            self.assertEqual(ck["pages"][key]["pageState"]["fields"], [str(n)])
        final = await self.c.final_state(self.h)
        self.assertEqual({p["task"]: p["sessionStorage"]["note"] for p in final["pages"]},
                         {"tab": "0", "second": "1"})

    async def test_inconsistent_initial_logins_leave_the_device_in_control(self):
        for key in (KEY, "bot/second"):
            f = frame(key=key, size=1, tab=key)
            f["d"]["origins"][ORIGIN]["localStorage_full"] = {"user": key}
            self.assertEqual(self.send(f)["t"], "synced")
        await self.move(keys=(KEY, "bot/second"))
        self.assertEqual(self.c.plugin.routes[SITE].get("failed"), "unavailable")
        self.assertFalse(self.h.pages)

    def cross_host_pair(self, domain, alternate, extra):
        other = "https://other.example.com"
        for key, origin, cookie in [(KEY, ORIGIN, domain), ("bot/second", other, alternate)]:
            f = frame(key=key, size=1, tab=key)
            f["d"]["url"] = origin + "/app"
            f["d"]["origins"] = {origin: f["d"]["origins"][ORIGIN]}
            f["d"]["cookies_up"] = [cookie] if cookie else []
            if extra:
                f["d"]["cookies_up"].append(dict(extra))
            self.assertEqual(self.send(f)["t"], "synced")
        return [KEY, "bot/second"]

    async def test_joint_cookie_conflicts_reject_the_batch_before_opening_either_origin(self):
        domain = {"name": "sid", "value": "X", "domain": ".example.com", "path": "/", "httpOnly": True}
        keys = self.cross_host_pair(domain, dict(domain, value="Y"), None)
        await self.move(keys=keys)
        self.assertEqual(self.c.plugin.routes[SITE].get("failed"), "unavailable")
        self.assertFalse(self.h.pages)
        self.assertFalse(self.c.engine.sessions)
        self.assertFalse(self.c.shadow(USER, SITE).cookies)

    def test_domain_cookie_removed_in_second_capture_is_inconsistent(self):
        domain = {"name": "sid", "value": "X", "domain": ".example.com", "path": "/"}
        keys = self.cross_host_pair(domain, None, None)
        self.c.adopt(self.h, self.request(keys=keys))
        self.assertIsNone(self.c.returned_shadow(self.h, self.h.tasks))

    def test_same_cookie_name_on_independent_hosts_does_not_conflict(self):
        cookie = {"name": "sid", "value": "one", "domain": "app.example.com", "path": "/", "hostOnly": True}
        common = {"name": "shared", "value": "same", "domain": ".example.com", "path": "/"}
        keys = self.cross_host_pair(cookie, dict(cookie, domain="other.example.com", value="two"), common)
        self.c.adopt(self.h, self.request(keys=keys))
        staged = self.c.returned_shadow(self.h, self.h.tasks)
        self.assertEqual(len(staged.cookies), 3)
        self.assertTrue(self.c.compatible_cookies([(ORIGIN + "/", [common]), ("https://other.example.com/", [common])], SITE))
        self.assertFalse(self.c.compatible_cookies([(ORIGIN + "/", [common]),
            ("https://other.example.com/", [dict(common, value="changed")])], SITE, required=set()))

    async def test_new_cookie_on_other_subdomain_survives_sibling_checkpoint(self):
        self.send(frame(size=2))
        await self.move()
        other = await self.c.engine.open(None, None, lambda _: None)
        other.cur = "https://other.example.com/app"
        self.h.pages["bot/second"] = {"es": other, "ck_keys": set()}
        await self.c.checkpoint(self.h, "bot/second")
        old = self.h.pages[KEY]["es"]
        await old.set_cookies([{"name": "sid", "domain": "app.example.com", "value": "member"}])
        await self.c.checkpoint(self.h, KEY)
        other.page_state = {"fields": ["note"]}
        await self.c.checkpoint(self.h, "bot/second")
        ck = self.c.store.get("ckpt", USER, SITE)
        self.assertEqual([c["name"] for c in ck["cookies"].values()], ["sid"])

    async def test_other_host_does_not_displace_the_matching_origin(self):
        self.send(frame(size=1))
        await self.move()
        self.h.pages[KEY]["es"].ls = {"account": "member"}
        await self.c.checkpoint(self.h, KEY)
        other = await self.c.engine.open(None, None, lambda _: None)
        other.cur = "https://other.example.com/else"
        self.h.pages["bot/other"] = {"es": other, "last": time.time() + 10, "lock": asyncio.Lock()}
        await self.c.checkpoint(self.h, "bot/other")
        shared = {}
        await self.c.cookies_for_new_page(self.h, "bot/new", {}, origin=ORIGIN, shared=shared)
        self.assertEqual(shared["localStorage"], {"account": "member"})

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

    async def test_login_screen_without_a_transfer_is_not_a_site_refusal(self):
        self.send(frame(token=None))
        check = {"signedIn": False, "requiresSignIn": True, "detail": RC.H.AUTH_SCREEN}
        start = dict(self.request(token=None), require_cloud=False)
        with patch.object(RC.H, "check", AsyncMock(return_value=check)):
            self.c.adopt(self.h, start)
            await self.c.takeover(self.h, "start")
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
