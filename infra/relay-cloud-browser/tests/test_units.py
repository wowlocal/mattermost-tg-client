#!/usr/bin/env python3
"""The service's hold logic without a browser: a fake engine and a fake plugin, the Cloud's methods called directly.

    python tests/test_units.py

Covers: a give-back waits for the running command and releases the queued ones (never run on a closed page); a
command that reaches a site being given back is released, not run; a cancelled queued command never runs; a Bring
back or Stop during the takeover is applied when it ends; an unknown hold (a restart) answers a giveback or a command
by sending the site back to the phone; a failed route call keeps the checkpoint; the mailbox's deleted cookies, url
and hosts; the jars merged by recency; the mailbox ack's epoch; the over-budget flag clears; shadows per person are
capped; the shadow starts over after a give-back; a takeover's engine error is unavailable, a signed-out check is
refused.
"""
import argparse
import asyncio
import os
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "service"))
os.environ.setdefault("RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS", "")
import relay_cloud as RC  # noqa: E402

SITE = "example.com"


class FakeSession:
    def __init__(self, engine, cookies=None, url="https://www.example.com/app"):
        self.engine = engine
        self.jar = {(c["name"], c["domain"], c.get("path") or "/"): dict(c) for c in (cookies or [])}
        self.cur = url
        self.closed = False
        self.release = asyncio.Event()
        self.ran = []
        self.interrupted = False
        self.ls = {}
        self.fail_export = False
        self.page_state = {"scrollY": 0}
        self.restored = None

    async def set_cookies(self, cookies):
        for c in cookies:
            self.jar[(c["name"], c["domain"], c.get("path") or "/")] = dict(c)
        return {"set": len(cookies), "failed": []}

    async def cookies(self):
        return [dict(c) for c in self.jar.values()]

    async def seed_origin(self, origin, data, replace=False):
        self.seeded = getattr(self, "seeded", {})
        self.seeded[origin] = data
        return {}

    async def goto(self, url, timeout=25):
        self.gotos = getattr(self, "gotos", []) + [url]
        self.cur = url
        return {"url": url, "status": 200}

    async def restore_state(self, ps):
        self.restored = ps
        return {}

    async def url(self):
        if self.fail_export:
            raise RuntimeError("page gone")
        return {"url": self.cur, "title": "t"}

    async def dump(self, opts=None):
        return {"localStorage": dict(self.ls), "sessionStorage": {}, "pageState": {**self.page_state, "url": self.cur}}

    async def eval(self, code, args=None, page=None):
        return {"signedIn": True}

    async def exec_command(self, cmd, ev, timeout=60):
        self.ran.append(cmd["id"])
        if cmd.get("action") == "slow":
            try:
                await asyncio.wait_for(self.release.wait(), timeout)
            except asyncio.TimeoutError:
                pass
        if cmd.get("action") == "passkey":
            self.notify({"page": 0, "body": {"type": "passkey", "method": "get", "origin": "https://www.example.com"}})
        if cmd.get("action") == "hand_over":
            return {"ok": True, "handover_id": cmd["id"], "handover_kind": "hand_over", "url": self.cur}
        if cmd.get("action") == "logout":
            self.jar = {k: v for k, v in self.jar.items() if k[0] != "sid"}
        if cmd.get("action") == "rotate":
            self.ls["oidc.user"] = "rt-" + cmd["id"]     # the page rotated its refresh token (localStorage)
        if cmd.get("action") == "setpref":
            self.jar[("pref", "www.example.com", "/")] = {"name": "pref", "value": cmd["id"], "domain": "www.example.com", "path": "/"}
        return {"ok": True, "outcome": "done"}

    async def interrupt(self, reason):
        self.interrupted = True
        self.release.set()

    async def close(self):
        self.closed = True


class FakeEngine:
    def __init__(self):
        self.sessions = []
        self.fail_open = False
        self.start_ms = 0
        self.on_exit = None

    async def open(self, ua, viewport, notify, site=None, profile=None):
        if self.fail_open:
            raise RuntimeError("engine down")
        s = FakeSession(self)
        s.notify = notify
        s.profile = profile
        s.viewport = viewport
        self.sessions.append(s)
        return s


class FakePlugin:
    def __init__(self):
        self.routes = {}
        self.calls, self.acks, self.results, self.released = [], [], {}, []
        self.down = False

    async def start(self):
        pass

    async def route(self, user, site, from_epoch, to, device, tier, reason, failed=None):
        self.calls.append((site, from_epoch, to, reason, failed))
        if self.down:
            return 0, {"error": "ClientConnectorError"}
        r = self.routes.setdefault(site, {"site": site, "state": "phone", "epoch": 0, "device": "d1"})
        if r["epoch"] != from_epoch:
            return 409, {"route": dict(r)}
        r.update({"state": to, "epoch": r["epoch"] + 1, "device": device, "failed": failed})
        return 200, {"route": dict(r)}

    async def ack(self, cid, device, epoch):
        self.acks.append(cid)
        return 200, {}

    async def result(self, cid, res):
        self.results[cid] = res
        return 204, {}

    async def release(self, cid, device, epoch):
        self.released.append(cid)
        return 200, {}

    async def presence(self, user):
        return {"online": False}


def make_cloud():
    state = tempfile.mkdtemp(prefix="relay-cloud-units-")
    sf = Path(state) / "secret"
    sf.write_text("unit-secret")
    args = argparse.Namespace(tier="standard", engine="webkit", port=0, host="127.0.0.1", plugin_url="http://x",
                              secret_file=str(sf), state_dir=str(Path(state) / "st"))
    c = RC.Cloud(args)
    c.plugin = FakePlugin()
    c.engine = FakeEngine()
    return c


def cmd(cid, action="snapshot", task="t1"):
    return {"id": cid, "action": action, "bot_user_id": "bot1", "task": task, "deadline": (RC.now() + 60) * 1000}


async def in_cloud(c, tasks=("t1",), cookies=None):
    """A hold taken over: committed with a shadow, then the takeover."""
    sh = c.shadow("u1", SITE)
    for t in tasks:
        sh.merge(f"bot1/{t}", {"url": "https://www.example.com/app", "cookies_up": [dict(x) for x in (cookies or [])]}, True, 10)
    c.plugin.routes[SITE] = {"site": SITE, "state": "committed", "epoch": 1, "device": "d1"}
    h = c.hold("u1", SITE)
    c.adopt(h, {"epoch": 1, "device": "d1", "hide_at": (RC.now() - 20) * 1000,
                "tasks": [{"bot": "bot1", "task": t, "url": "https://www.example.com/app"} for t in tasks]})
    await c.takeover(h, "need")
    return h


class T:
    def __init__(self):
        self.ok = self.fail = 0

    def check(self, name, cond, detail=""):
        if cond:
            self.ok += 1
            print(f"  ok   {name}")
        else:
            self.fail += 1
            print(f"  FAIL {name} {detail}")


async def concurrent_capacity(t):
    # Simulate the scheduler gap between a successful cap check and a usable engine page.
    def slow_engine(c):
        original = c.engine.open

        async def open_later(*args, **kwargs):
            await asyncio.sleep(.02)
            return await original(*args, **kwargs)
        c.engine.open = open_later

    def commit(c, user, i, count=1):
        site = f"s{i}.example.com"
        h = c.hold(user, site)
        tasks = [{"bot": "bot1", "task": f"t{n}"} for n in range(count)]
        c.adopt(h, {"epoch": 1, "cloud_first": True, "tasks": tasks, "fresh": [f"bot1/t{n}" for n in range(count)]})
        c.plugin.routes[site] = {"epoch": 1, "state": "committed"}
        return h

    c = make_cloud()
    slow_engine(c)
    group = [commit(c, "person", i, 2) for i in range(5)]
    await asyncio.gather(*(c.takeover(h, "need") for h in group))
    t.check("parallel multi-tab takeovers respect the person's limit",
            c.live_pages() == RC.CAP_PER_PERSON and len(c.engine.sessions) == RC.CAP_PER_PERSON, c.live_pages())
    t.check("over-cap sites go back to the phone without half-opening a site",
            sum(r.get("failed") == "cloud_full" and r["state"] == "phone" for r in c.plugin.routes.values()) == 2)

    c = make_cloud()
    slow_engine(c)
    group = [commit(c, str(i), i) for i in range(RC.CAP_PER_SERVICE + 4)]
    await asyncio.gather(*(c.takeover(h, "need") for h in group))
    t.check("parallel people respect the service limit",
            c.live_pages() == RC.CAP_PER_SERVICE and len(c.engine.sessions) == RC.CAP_PER_SERVICE, c.live_pages())

    c = make_cloud()
    h = await in_cloud(c)
    slow_engine(c)
    await asyncio.gather(*(c.run_command(h, cmd(str(i), task=f"extra{i}"), h.epoch) for i in range(8)))
    t.check("concurrent extra tabs of a live site respect the same limit",
            c.live_pages() == RC.CAP_PER_PERSON and sum(r.get("error") == "cloud_full" for r in c.plugin.results.values()) == 3,
            c.live_pages())
    closing, release = asyncio.Event(), asyncio.Event()
    session = h.pages["bot1/t1"]["es"]

    async def close_later():
        closing.set()
        await release.wait()
        session.closed = True

    session.close = close_later
    close = asyncio.create_task(c.close_page(h, "bot1/t1"))
    await asyncio.wait_for(closing.wait(), 2)
    t.check("exporting or closing a tab does not release its browser slot early",
            c.over_cap("u1", 1) and c.live_pages() == RC.CAP_PER_PERSON - 1)
    release.set()
    await close
    await c.run_command(h, cmd("next", task="replacement"), h.epoch)
    t.check("the next tab takes a freed slot", c.plugin.results["next"].get("ok") and c.live_pages() == RC.CAP_PER_PERSON)

    c = make_cloud()
    c.engine.fail_open = True
    await c.takeover(commit(c, "person", 1, RC.CAP_PER_PERSON), "need")
    t.check("engine failure frees all slots", not c.over_cap("person", RC.CAP_PER_PERSON))
    c.engine.fail_open = False
    await c.takeover(commit(c, "person", 2, RC.CAP_PER_PERSON), "need")
    t.check("full capacity available after failure", c.live_pages() == RC.CAP_PER_PERSON)


async def restart_draft(t):
    c = make_cloud()
    sid = {"name": "sid", "value": "test", "domain": "www.example.com", "path": "/"}
    h = await in_cloud(c, cookies=[sid])
    h.cloud_first = True
    key = "bot1/t1"
    es = h.pages[key]["es"]
    field = {"sel": "#memo", "kind": "input", "value": "unsent"}
    es.page_state = {"url": es.cur, "fields": [field]}
    original_result = c.plugin.result
    async def verify_before_answer(cid, result):
        on_disk = c.store.get("ckpt", h.user, SITE)
        t.check("the draft is durable before the plugin receives the result",
                on_disk["pages"][key]["pageState"] == es.page_state)
        return await original_result(cid, result)

    c.plugin.result = verify_before_answer
    await c.run_command(h, cmd("edit", "type"), h.epoch)
    c.plugin.result = original_result
    ck = c.store.get("ckpt", h.user, SITE)
    t.check("editing a field without storage changes updates the checkpoint",
            ck["pages"][key]["pageState"] == es.page_state)
    before = es.cur
    es.cur += "?step=2"
    await c.checkpoint(h, key)
    t.check("URL change alone updates the checkpoint", c.store.get("ckpt", h.user, SITE)["pages"][key]["url"] == es.cur)
    es.cur = before
    await c.checkpoint(h, key)
    ck = c.store.get("ckpt", h.user, SITE)

    reboot = make_cloud()
    reboot.store, reboot.plugin = c.store, c.plugin
    back, _ = await reboot.give_back_checkpoint(h.user, SITE, ck)
    jar = c.store.get("jar", h.user, SITE)
    commit = ck["epoch"] + 2
    def resume(tab=key, url=es.cur, epoch=commit, seed=jar):
        return reboot.restart_page(jar, seed, epoch, tab, url, SITE)
    t.check("after a restart the unchanged task can recover its draft", back and resume() == es.page_state)
    t.check("another user's encrypted store cannot supply that task", c.store.get("jar", "u2", SITE) is None)
    t.check("another task, bot, URL, or epoch cannot inherit a draft",
            all(s is None for s in (resume(tab="bot2/t1"), resume(tab="bot1/t2"), resume(url=es.cur + "/other"),
                                   resume(epoch=commit + 1))))
    t.check("another login cannot inherit the draft", resume(seed={"cookies": [dict(sid, value="other")]}) is None)
    if jar.get("restart"):
        jar["restart"]["until"] = RC.now() - 1
        t.check("a draft expires", resume() is None)

    h2 = reboot.hold(h.user, SITE)
    reboot.plugin.routes[SITE] = {"epoch": commit, "state": "committed"}
    reboot.adopt(h2, {"epoch": commit, "cloud_first": True, "tasks": [{"bot": "bot1", "task": "t1", "url": es.cur}]})
    await reboot.takeover(h2, "need")
    t.check("the first read resumes the matching tab only", h2.pages[key]["es"].restored == es.page_state)
    await reboot.run_command(h2, cmd("sign-out", "logout"), h2.epoch)
    # The next checkpoint must not resurrect the cookie that sign-out removed.
    ck = c.store.get("ckpt", h.user, SITE)
    t.check("sign-out clears a previous checkpoint's cookie", not ck["cookies"])
    await reboot.give_back(h2, "person")
    t.check("normal give-back discards restart state", "restart" not in c.store.get("jar", h.user, SITE))


async def main():
    t = T()
    RC.STEP_WAIT_S = 1.0
    await restart_draft(t)
    await concurrent_capacity(t)
    sid = {"name": "sid", "value": "good", "domain": "www.example.com", "path": "/"}

    # 1. a give-back waits for the running command, then releases the queued one (never run on a closed page)
    c = make_cloud()
    h = await in_cloud(c, cookies=[sid])
    t.check("taken over", h.state == "cloud" and c.plugin.routes[SITE]["state"] == "cloud", h.summary())
    es = h.pages["bot1/t1"]["es"]
    run1 = asyncio.create_task(c.run_command(h, cmd("c1", "slow"), h.epoch))
    await asyncio.sleep(0.05)
    run2 = asyncio.create_task(c.run_command(h, cmd("c2"), h.epoch))
    await asyncio.sleep(0.05)
    gb = asyncio.create_task(c.give_back(h, "person", "d1"))
    await asyncio.sleep(0.1)
    t.check("the give-back waits for the running step", not es.closed and h.state == "returning", h.summary())
    es.release.set()
    await asyncio.gather(run1, run2, gb)
    t.check("the queued command never ran and was released", "c2" not in es.ran and "c2" in c.plugin.released and "c2" not in c.plugin.results,
            (es.ran, c.plugin.released))
    t.check("the running command finished and was answered", "c1" in c.plugin.results)
    t.check("the route is the phone's and the checkpoint is gone", c.plugin.routes[SITE]["state"] == "phone"
            and c.store.get("ckpt", "u1", SITE) is None, c.plugin.routes[SITE])

    # 2. a command reaching a site being given back is released, not acked
    c = make_cloud()
    h = await in_cloud(c)
    h.state = "returning"
    await c.run_command(h, cmd("c3"), h.epoch)
    t.check("a command during the give-back is released, not acked", "c3" in c.plugin.released and "c3" not in c.plugin.acks)
    h.state = "cloud"

    # 3. a queued command the bot cancelled never runs
    es = h.pages["bot1/t1"]["es"]
    run1 = asyncio.create_task(c.run_command(h, cmd("c4", "slow"), h.epoch))
    await asyncio.sleep(0.05)
    run2 = asyncio.create_task(c.run_command(h, cmd("c5"), h.epoch))
    await asyncio.sleep(0.05)
    for hh in c.holds.values():
        if "c5" in hh.queued:
            hh.cancelled.add("c5")
    es.release.set()
    await asyncio.gather(run1, run2)
    t.check("a cancelled queued command never runs", "c5" not in es.ran and (c.plugin.results.get("c5") or {}).get("error") == "cancelled",
            c.plugin.results.get("c5"))

    # 4. a Bring back and a Stop during the takeover are applied when it ends
    c = make_cloud()
    sh = c.shadow("u1", SITE)
    for task in ("t1", "t2"):
        sh.merge(f"bot1/{task}", {"url": "https://www.example.com/app"}, True, 10)
    c.plugin.routes[SITE] = {"site": SITE, "state": "committed", "epoch": 1, "device": "d1"}
    h = c.hold("u1", SITE)
    c.adopt(h, {"epoch": 1, "device": "d1", "hide_at": (RC.now() - 20) * 1000,
                "tasks": [{"bot": "bot1", "task": x, "url": "https://www.example.com/app"} for x in ("t1", "t2")]})
    h.pending_stops.add("bot1/t2")
    h.pending_giveback = ("person", "d2")
    await c.takeover(h, "need")
    t.check("a Bring back asked during the takeover gives the site back after it", c.plugin.routes[SITE]["state"] == "phone"
            and c.plugin.routes[SITE]["device"] == "d2" and h.state == "idle", c.plugin.routes[SITE])
    t.check("a task stopped during the takeover was not opened", all(s.cur for s in c.engine.sessions) and len(c.engine.sessions) == 1,
            len(c.engine.sessions))

    # 5. an unknown hold (a restart): a giveback or a command sends the site back to the phone
    c = make_cloud()
    c.plugin.routes[SITE] = {"site": SITE, "state": "cloud", "epoch": 7, "device": "cloud:standard"}
    await c.orphan("u1", SITE, 7, "d1")
    t.check("a giveback for a hold this process does not know goes to the phone", c.plugin.routes[SITE]["state"] == "phone"
            and c.plugin.routes[SITE]["failed"] == "cloud_restarted", c.plugin.routes[SITE])
    c.plugin.routes[SITE] = {"site": SITE, "state": "cloud", "epoch": 9, "device": "cloud:standard"}
    await c.run_command(c.hold("u1", SITE), cmd("c6"), 9)
    t.check("a command for an unknown hold sends the site back, unacked", c.plugin.routes[SITE]["state"] == "phone"
            and "c6" not in c.plugin.acks, c.plugin.routes[SITE])

    # 6. a failed route call keeps the checkpoint; the mailbox has deleted cookies, url and hosts; jars by recency
    c = make_cloud()
    RC.ROUTE_TRIES = 2
    h = await in_cloud(c, tasks=("t1", "t2"), cookies=[sid])
    await c.run_command(h, cmd("c7", "setpref", "t1"), h.epoch)
    await asyncio.sleep(0.01)
    await c.run_command(h, cmd("c8", "setpref", "t2"), h.epoch)     # t2 is the more recently active page
    for key in ("bot1/t1", "bot1/t2"):
        h.pages[key]["es"].jar = {k: v for k, v in h.pages[key]["es"].jar.items() if k[0] != "sid"}   # the cloud signed out
    c.plugin.down = True
    await c.give_back(h, "person")
    t.check("a give-back whose route call fails keeps the checkpoint", c.store.get("ckpt", "u1", SITE) is not None)
    mail = c.store.get("mail", "u1", SITE) or {}
    t.check("the mailbox names the cookie the cloud deleted", any(d.get("name") == "sid" for d in mail.get("deleted", [])), mail.get("deleted"))
    t.check("the mailbox has url and hosts", mail.get("url", "").startswith("https://www.example.com") and "www.example.com" in mail.get("hosts", []),
            (mail.get("url"), mail.get("hosts")))
    pref = [x for x in mail.get("cookies", []) if x["name"] == "pref"]
    t.check("the jars merge: the most recently active page's cookie wins", len(pref) == 1 and pref[0]["value"] == "c8", pref)
    c.plugin.down = False
    c.plugin.routes[SITE]["state"] = "cloud"
    for user, site, ck in c.store.all("ckpt"):
        await c.give_back_checkpoint(user, site, ck, epoch=c.plugin.routes[SITE]["epoch"])
    t.check("the kept checkpoint goes back once the plugin answers", c.store.get("ckpt", "u1", SITE) is None
            and c.plugin.routes[SITE]["state"] == "phone")
    RC.ROUTE_TRIES = 6

    # 7. the shadow starts over after a give-back: the final state, no page base (the next delta asks for a full sync)
    sh7 = c.shadows.get(("u1", SITE))
    t.check("the shadow starts over from the final state after the give-back", sh7 is not None and sh7.pages == {}
            and "sid" not in {x["name"] for x in sh7.cookies.values()} and "pref" in {x["name"] for x in sh7.cookies.values()},
            (sh7 and sh7.pages, sh7 and list(sh7.cookies)))

    # A missing snapshot after a manual login must not open the task from a stale jar.
    for sig in (None, {}):
        c = make_cloud()
        sh = c.shadow("u1", SITE)
        sh.merge("bot1/t1", {"url":"https://www.example.com/app","phoneSignature":sig}, True, 10)
        c.plugin.routes[SITE] = {"site": SITE, "state": "committed", "epoch": 1, "device": "d1"}
        h = c.hold("u1", SITE)
        c.adopt(h, {"epoch": 1, "device": "d1", "require_cloud": True,
                    "hide_at": (RC.now() - 20) * 1000, "tasks": [{"bot": "bot1", "task": "t1"}]})
        await c.takeover(h, "need")
        t.check("no user return without the device signature", c.plugin.routes[SITE].get("failed") == "unavailable" and not h.pages)

    from unittest.mock import AsyncMock, patch
    for last, accepted in (({"logoutAffordance":True},True),({"logoutAffordance":False},False),
                           ({"passwordField":True},False)):
        page=AsyncMock()
        page.url.return_value={"url":"https://www.example.com/account"}
        page.eval.side_effect=[{"logoutAffordance":False}]*3+[last]
        with patch.object(RC.H.asyncio, "sleep", new=AsyncMock()):
            checked=await RC.H.check(page,{"logoutAffordance":True,"passwordField":False})
        t.check("wait for a late sign-out link without navigating again",
                checked["signedIn"]==accepted and page.eval.await_count==4 and not page.goto.called)

    # 8. failure codes: an engine error is unavailable (transient), a signed-out check is refused
    c = make_cloud()
    c.engine.fail_open = True
    h = await in_cloud(c)
    t.check("an engine error reports unavailable, not refused", c.plugin.routes[SITE].get("failed") == "unavailable", c.plugin.routes[SITE])
    c = make_cloud()
    orig = RC.H.check

    async def signed_out(es, sig=None):
        return {"signedIn": False, "detail": "signed out"}
    RC.H.check = signed_out
    sh = c.shadow("u1", SITE)
    sh.merge("bot1/t1", {"url": "https://www.example.com/app", "phoneSignature": {"logoutAffordance": True}}, True, 10)
    c.plugin.routes[SITE] = {"site": SITE, "state": "committed", "epoch": 1, "device": "d1"}
    h = c.hold("u1", SITE)
    c.adopt(h, {"epoch": 1, "device": "d1", "hide_at": (RC.now() - 20) * 1000, "tasks": [{"bot": "bot1", "task": "t1"}]})
    await c.takeover(h, "need")
    RC.H.check = orig
    t.check("a failed signed-in check reports refused", c.plugin.routes[SITE].get("failed") == "refused", c.plugin.routes[SITE])
    t.check("no engine session is left open", all(s.closed for s in c.engine.sessions), [s.closed for s in c.engine.sessions])

    # 9. the over-budget flag clears; shadows per person are capped
    sh = RC.Shadow("u1", SITE)
    big = "x" * (RC.BUDGET_TOTAL + 10)
    sh.merge("bot1/t1", {"origins": {"https://www.example.com": {"ls_set": {"k": big}}}}, False, 10)
    over = bool(sh.over_budget)
    sh.bytes_window.clear()
    sh.merge("bot1/t1", {"origins": {"https://www.example.com": {"ls_del": ["k"]}}}, False, 10)
    t.check("the over-budget flag clears when the origin is back under", over and not sh.over_budget, sh.over_budget)
    # 9b. hosts in play (an identity provider the page went through): its cookies are carried, a bare TLD never
    sh = RC.Shadow("u1", SITE)
    sh.merge("bot1/t1", {"hosts": ["www.example.com", "idp.login.test"],
                         "cookies_up": [{"name": "sid", "value": "a", "domain": "www.example.com", "path": "/"},
                                        {"name": "idp", "value": "b", "domain": ".login.test", "path": "/"},
                                        {"name": "tld", "value": "c", "domain": ".test", "path": "/"},
                                        {"name": "ads", "value": "d", "domain": "ads.other.test", "path": "/"}]}, True, 10)
    names = sorted(c["name"] for c in sh.cookies.values())
    t.check("the identity provider's cookie is carried, a TLD's and an unrelated host's are not", names == ["idp", "sid"], names)
    t.check("the bundle names the hosts in play", sh.bundle()["play_hosts"] == ["idp.login.test"], sh.bundle()["play_hosts"])
    c = make_cloud()
    for i in range(RC.SHADOWS_PER_PERSON + 5):
        c.shadow("u1", f"s{i}.example")
    t.check("shadows per person are capped", sum(1 for k in c.shadows if k[0] == "u1") == RC.SHADOWS_PER_PERSON)

    # 10. a new-task page respects the cap
    c = make_cloud()
    h = await in_cloud(c)
    RC.CAP_PER_PERSON, cap = 1, RC.CAP_PER_PERSON
    await c.run_command(h, cmd("c9", "snapshot", "t9"), h.epoch)
    RC.CAP_PER_PERSON = cap
    t.check("a new task over the cap is answered cloud_full", (c.plugin.results.get("c9") or {}).get("error") == "cloud_full")

    # 11. the signed-in check compares only what the phone reported (the devices send pageSignature() only)
    device_sig = {"passwordField": False, "loginPath": False, "path": "/wp-admin/", "host": "wp.example.com", "title": "Dashboard"}
    signed_in_cloud = {"loginAffordance": True, "logoutAffordance": True, "passwordField": False, "loginPath": False,
                       "signedOutText": False, "authFailures": 0, "lastAuth": None, "wall": None}
    ok, why = RC.H.generic_verdict(device_sig, signed_in_cloud)
    t.check("a device signature without affordances does not refuse a signed-in page with a sign-in link", ok, why)
    ok, why = RC.H.generic_verdict(device_sig, {**signed_in_cloud, "passwordField": True})
    t.check("a cloud page with a password field the phone lacked is refused", not ok, why)
    ok, why = RC.H.generic_verdict({**device_sig, "loginAffordance": False}, signed_in_cloud)
    t.check("a sign-in link alone does not refuse the page", ok, why)
    ok, why = RC.H.generic_verdict({**device_sig, "signedOutText": False}, {**signed_in_cloud, "signedOutText": True})
    t.check("a page that says it is signed out is still refused", not ok, why)
    ok, why = RC.H.generic_verdict(device_sig, {**signed_in_cloud, "wall": "cf-chl"})
    t.check("a challenge page in the cloud is refused", not ok, why)

    # 12. a task that joined the hold takes the bot's eval grant from another task of the same bot
    h = RC.Hold("u1", SITE)
    h.eval = {"bot1/t1": {"trusted": True, "origins": []}, "bot2/t1": {"trusted": False, "origins": ["https://x"]}}
    t.check("the bot's grant covers its joined task", RC.Cloud.eval_grant(h, "bot1/t9") == {"trusted": True, "origins": []})
    t.check("another bot's grant does not", RC.Cloud.eval_grant(h, "bot3/t1") == {})
    t.check("a task's own grant comes first", RC.Cloud.eval_grant(h, "bot2/t1")["origins"] == ["https://x"])

    # 13. a command queued behind the running one when the person stops the task answers stopped, never runs
    c = make_cloud()
    h = await in_cloud(c)
    es = h.pages["bot1/t1"]["es"]
    run1 = asyncio.create_task(c.run_command(h, cmd("s1", "slow"), h.epoch))
    await asyncio.sleep(0.05)
    run2 = asyncio.create_task(c.run_command(h, cmd("s2"), h.epoch))
    await asyncio.sleep(0.05)
    await c.stop_page(h, "bot1/t1")
    await asyncio.gather(run1, run2)
    t.check("a queued command after Stop answers stopped and never runs", "s2" not in es.ran
            and (c.plugin.results.get("s2") or {}).get("error") == "stopped", c.plugin.results.get("s2"))

    # 14. a takeover that takes too long is cut short: its sessions closed, the site back on the phone (unavailable)
    c = make_cloud()
    RC.TAKEOVER_LIMIT_S, limit = 0.3, RC.TAKEOVER_LIMIT_S
    orig_import = RC.H.import_state

    async def slow_import(*a, **k):
        await asyncio.sleep(5)
    RC.H.import_state = slow_import
    h = await in_cloud(c)
    RC.H.import_state, RC.TAKEOVER_LIMIT_S = orig_import, limit
    t.check("a takeover past its limit goes back unavailable and closes what it opened",
            c.plugin.routes[SITE].get("failed") == "unavailable" and h.state == "idle" and all(s.closed for s in c.engine.sessions),
            (c.plugin.routes[SITE], [s.closed for s in c.engine.sessions]))

    # 15. a page that asks for a passkey: the step answers needs_person with a passkey hand-over, the site goes back
    c = make_cloud()
    h = await in_cloud(c)
    await c.run_command(h, cmd("p1", "passkey"), h.epoch)
    res = c.plugin.results.get("p1") or {}
    t.check("a passkey request answers needs_person with a hand-over", res.get("error") == "needs_person"
            and res.get("handover_kind") == "passkey" and str(res.get("handover_id", "")).startswith("pk-")
            and "phone" in res.get("handover_message", ""), res)
    for _ in range(50):
        if c.plugin.routes[SITE]["state"] == "phone":
            break
        await asyncio.sleep(0.05)
    t.check("the site goes back to the phone for the hand-over", c.plugin.routes[SITE]["state"] == "phone"
            and any(call[2] == "phone" and call[3] == "handover" for call in c.plugin.calls), c.plugin.calls[-1:])

    # 16. a task that ends in the cloud (the bot closes its last page): the task-end mailbox carries the page's last
    # cookies and storage (a refresh token it rotated), the page marked ended; never an empty bundle
    c = make_cloud()
    h = await in_cloud(c, cookies=[sid])
    await c.run_command(h, cmd("r1", "rotate"), h.epoch)
    await c.run_command(h, cmd("x1", "close"), h.epoch)
    for _ in range(50):
        if c.plugin.routes[SITE]["state"] == "phone":
            break
        await asyncio.sleep(0.05)
    mail = c.store.get("mail", "u1", SITE) or {}
    ls = ((mail.get("origins") or {}).get("https://www.example.com") or {}).get("localStorage") or {}
    t.check("a task-end give-back's mailbox has the closed page's storage", ls.get("oidc.user") == "rt-r1", mail.get("origins"))
    t.check("and its cookies", any(x.get("name") == "sid" for x in mail.get("cookies", [])), mail.get("cookies"))
    t.check("and the page, marked ended", [(p.get("task"), p.get("ended")) for p in mail.get("pages", [])] == [("t1", True)], mail.get("pages"))
    t.check("the closed pages are forgotten after the give-back", h.closed == {} and h.state == "idle", h.closed)

    # 17. the closed page's export fails: the mailbox comes from the checkpoint (the state after the last command), not empty
    c = make_cloud()
    h = await in_cloud(c, cookies=[sid])
    await c.run_command(h, cmd("r2", "rotate"), h.epoch)
    h.pages["bot1/t1"]["es"].fail_export = True
    await c.run_command(h, cmd("x2", "close"), h.epoch)
    for _ in range(50):
        if c.plugin.routes[SITE]["state"] == "phone":
            break
        await asyncio.sleep(0.05)
    mail = c.store.get("mail", "u1", SITE) or {}
    ls = ((mail.get("origins") or {}).get("https://www.example.com") or {}).get("localStorage") or {}
    t.check("an export that fails at the close falls back to the checkpoint", ls.get("oidc.user") == "rt-r2"
            and [p.get("ended") for p in mail.get("pages", [])] == [True], (mail.get("origins"), mail.get("pages")))

    # 18. a refresh token rotated in the cloud, then a give-back: the next cloud start (before the phone syncs again)
    # starts from the rotated token, not from the phone's state before the commit (which the cloud has spent)
    c = make_cloud()
    sh = c.shadow("u1", SITE)
    sh.merge("bot1/t1", {"url": "https://www.example.com/app", "cookies_up": [dict(sid)],
                         "origins": {"https://www.example.com": {"localStorage_full": {"oidc.user": "rt-phone-before"}}}}, True, 10)
    c.plugin.routes[SITE] = {"site": SITE, "state": "committed", "epoch": 1, "device": "d1"}
    h = c.hold("u1", SITE)
    c.adopt(h, {"epoch": 1, "device": "d1", "hide_at": (RC.now() - 20) * 1000, "tasks": [{"bot": "bot1", "task": "t1", "url": "https://www.example.com/app"}]})
    await c.takeover(h, "need")
    t.check("the first takeover starts from the phone's token", (h.pages["bot1/t1"]["es"].seeded.get("https://www.example.com") or {}).get("localStorage", {}).get("oidc.user") == "rt-phone-before",
            h.pages["bot1/t1"]["es"].seeded)
    h.pages["bot1/t1"]["es"].ls = {"oidc.user": "rt-cloud-rotated"}       # the cloud's page rotated it
    await c.give_back(h, "person", "d1")
    sh18 = c.shadows.get(("u1", SITE))
    t.check("the shadow after the give-back holds the rotated token, no page base", sh18 is not None and sh18.pages == {}
            and sh18.origins.get("https://www.example.com", {}).get("localStorage", {}).get("oidc.user") == "rt-cloud-rotated",
            sh18 and sh18.origins)
    # the phone does not sync again; the bot starts in the cloud (an away commit)
    c.plugin.routes[SITE]["state"] = "committed"
    c.adopt(h, {"epoch": c.plugin.routes[SITE]["epoch"], "device": "d1", "hide_at": (RC.now() - 20) * 1000,
                "tasks": [{"bot": "bot1", "task": "t2", "url": "https://www.example.com/app"}]})
    await c.takeover(h, "need")
    es2 = (h.pages.get("bot1/t2") or {}).get("es")
    got = ((es2.seeded if es2 else {}).get("https://www.example.com") or {}).get("localStorage", {}).get("oidc.user")
    t.check("the next cloud start starts from the rotated token", got == "rt-cloud-rotated", (h.summary(), got))
    t.check("and the cookies the cloud kept", es2 is not None and any(k[0] == "sid" for k in es2.jar), es2 and list(es2.jar))

    # 19. cloud-first (docs/relay-cloud-first.md): a fresh start opens no address (the held open navigates), waits for
    # the seed, and the seed merges under the jar rule
    c = make_cloud()
    c.store.put("jar", "u1", SITE, {"cookies": [dict(sid, value="cloud-rotated")], "origins": {}, "gen": 100})
    c.plugin.routes[SITE] = {"site": SITE, "state": "committed", "epoch": 1, "device": ""}
    h = c.hold("u1", SITE)
    c.adopt(h, {"epoch": 1, "device": "", "hide_at": (RC.now() - 10) * 1000, "need": True, "cloud_first": True,
                "fresh": ["bot1/t1"], "seed_wait_ms": 2500, "tasks": [{"bot": "bot1", "task": "t1", "url": "https://www.example.com/app"}]})
    t.check("a start waits for the seed", h.seed_until > RC.now() and not h.seeded and h.cloud_first, h.summary())
    display = {"ua": "test WebView", "languages": ["ru", "ru-RU", "en-US"], "tz": "Europe/Amsterdam",
               "screen": {"width": 412, "height": 915}, "dpr": 2.625}
    st, ans = c.apply_seed("u1", SITE, {"epoch": 1, "applied_gen": 50, "deviceProfile": dict(display, arbitrary="ignore"),
                                        "cookies": [dict(sid, value="phone-old"),
                                                                                  {"name": "theme", "value": "dark", "domain": "www.example.com", "path": "/"},
                                                                                  {"name": "x", "value": "1", "domain": "other.example", "path": "/"}]})
    sh = c.shadows.get(("u1", SITE))
    vals = {k.split("|")[0]: v["value"] for k, v in (sh.cookies if sh else {}).items()}
    t.check("a phone behind the jar: the jar's cookie wins, the phone fills the rest, other sites are dropped",
            st == 200 and vals == {"sid": "cloud-rotated", "theme": "dark"}, (st, ans, vals))
    st2, ans2 = c.apply_seed("u1", SITE, {"epoch": 1, "applied_gen": 200, "cookies": [dict(sid, value="phone-new")]})
    t.check("only the first seed of an epoch counts", ans2.get("kept") == "first" and vals["sid"] == "cloud-rotated", ans2)
    await c.takeover(h, "need")
    es = (h.pages.get("bot1/t1") or {}).get("es")
    t.check("the fresh page got the cookies and no address", es is not None and not getattr(es, "gotos", []) and
            any(k[0] == "sid" and v["value"] == "cloud-rotated" for k, v in es.jar.items()), es and (getattr(es, "gotos", None), es.jar))
    t.check("and it is the cloud's", h.state == "cloud" and c.plugin.routes[SITE]["state"] == "cloud", h.summary())
    t.check("a fresh seed supplies only validated display settings before the first navigation",
            es.profile == display and es.viewport == display["screen"])
    await c.run_command(h, cmd("next-tab", task="other"), h.epoch)
    other = h.pages["bot1/other"]["es"]
    t.check("another task on the held site uses the same display settings",
            other.profile == display and other.viewport == display["screen"])
    await c.give_back(h, "person")
    t.check("the hold releases display settings with the page", h.presentation is None)
    # A phone may be offline or miss the seed window on the next task. The settings are local
    # to this user's site. A newer profile wins and resets the measured viewport.
    sh = c.shadow("u1", SITE)
    phone_size = {"width": 412, "height": 720}
    sh.remember_display(display, phone_size)
    committed = c.plugin.routes[SITE]
    committed["state"] = "committed"
    c.adopt(h, {"epoch": committed["epoch"], "cloud_first": True, "fresh": ["bot1/t3"],
                "tasks": [{"bot": "bot1", "task": "t3"}]})
    await c.takeover(h, "need")
    resumed = h.pages["bot1/t3"]["es"]
    t.check("a missed seed can reuse the last display and measured viewport for this site",
            resumed.profile == display and resumed.viewport == phone_size)
    reboot = make_cloud()
    reboot.store, reboot.plugin = c.store, c.plugin
    ck = c.store.get("ckpt", "u1", SITE)
    await reboot.give_back_checkpoint("u1", SITE, ck)
    restored = reboot.shadow("u1", SITE)
    t.check("restart before a new seed keeps the active display and its original deadline",
            restored.recent_display() == (display, phone_size) and restored.display[0] == sh.display[0])
    t.check("display data stays out of persistent site state and the phone's mailbox",
            all("display" not in reboot.store.get(kind, "u1", SITE) for kind in ("jar", "mail")))
    t.check("a recovered display does not leave a checkpoint behind", reboot.store.get("ckpt", "u1", SITE) is None)
    t.check("no display crosses users or sites", c.shadow("u2", SITE).recent_display() == (None, None)
            and c.shadow("u1", "other.example").recent_display() == (None, None))
    sh.remember_display(dict(display, dpr=3))
    t.check("changed display settings drop the old viewport", sh.recent_display()[1] is None)
    sh.display = (RC.now() - 1, display, phone_size)
    t.check("display fallback expires", sh.recent_display() == (None, None))
    t.check("display settings stay out of site storage", "deviceProfile" not in c.store.get("jar", "u1", SITE))

    # 20. a phone that applied the jar's generation: its cookies win
    c = make_cloud()
    c.store.put("jar", "u1", SITE, {"cookies": [dict(sid, value="cloud")], "origins": {}, "gen": 100})
    c.plugin.routes[SITE] = {"site": SITE, "state": "committed", "epoch": 3, "device": ""}
    h = c.hold("u1", SITE)
    c.adopt(h, {"epoch": 3, "hide_at": (RC.now() - 10) * 1000, "need": True, "cloud_first": True, "seed_wait_ms": 2500,
                "tasks": [{"bot": "bot1", "task": "t1", "url": "https://www.example.com/app"}]})
    c.apply_seed("u1", SITE, {"epoch": 3, "applied_gen": 100, "cookies": [dict(sid, value="phone-signed-in-again")]})
    sh = c.shadows.get(("u1", SITE))
    t.check("a phone at the jar's generation: its cookie wins", sh and [v["value"] for v in sh.cookies.values()] == ["phone-signed-in-again"],
            sh and sh.cookies)
    st, _ = c.apply_seed("u1", SITE, {"epoch": 2, "cookies": []})
    t.check("a seed of another epoch is refused", st == 409)
    st, ans = c.apply_seed("u9", SITE, {"epoch": 4, "deviceProfile": display,
                                        "cookies": [{"name": "sid", "value": "early", "domain": "www.example.com", "path": "/"}]})
    t.check("a seed before its commit is kept", st == 202 and ans.get("buffered"), (st, ans))
    h9 = c.hold("u9", SITE)
    c.adopt(h9, {"epoch": 4, "site": SITE, "user_id": "u9", "tasks": [], "cloud_first": True, "seed_wait_ms": 2500})
    sh9 = c.shadows.get(("u9", SITE))
    t.check("a pre-commit seed stays with its own account", h9.presentation == display and h.presentation is None)
    t.check("the kept seed is merged when the commit arrives", h9.seeded and sh9 and any(v["value"] == "early" for v in sh9.cookies.values()),
            sh9 and sh9.cookies)
    # a reopen (not fresh) loads the task's address
    await c.takeover(h, "need")
    es = (h.pages.get("bot1/t1") or {}).get("es")
    t.check("a reopened page loads its last address", es is not None and getattr(es, "gotos", []) == ["https://www.example.com/app"],
            es and getattr(es, "gotos", None))

    # 21. idle_end: the state comes back with every page ended, and a jar generation (not while a command is recent)
    h.last_command = RC.now()
    await c.give_back(h, "idle_end")
    t.check("idle_end does not end a hold with a recent command", h.state == "cloud", h.state)
    h.last_command = RC.now() - RC.CLOUD_FIRST_IDLE_S - 1
    await c.give_back(h, "idle_end")
    mail = c.store.get("mail", "u1", SITE) or {}
    jar = c.store.get("jar", "u1", SITE) or {}
    t.check("idle_end's mailbox marks every page ended", mail.get("pages") and all(p.get("ended") for p in mail["pages"]), mail.get("pages"))
    t.check("the mailbox and the jar carry the same generation", mail.get("gen") and mail.get("gen") == jar.get("gen"), (mail.get("gen"), jar.get("gen")))
    t.check("the route is the phone's", c.plugin.routes[SITE]["state"] == "phone")

    # 22. a page on another registrable domain at the give-back brings that site's cookies (review #11)
    c = make_cloud()
    h = await in_cloud(c, cookies=[sid])
    es = h.pages["bot1/t1"]["es"]
    es.cur = "https://accounts.idp.example/login?flow=1"
    es.jar[("flow", "accounts.idp.example", "/")] = {"name": "flow", "value": "f1", "domain": "accounts.idp.example", "path": "/"}
    es.jar[("track", "ads.example", "/")] = {"name": "track", "value": "t", "domain": "ads.example", "path": "/"}
    await c.give_back(h, "handover")
    mail = c.store.get("mail", "u1", SITE) or {}
    names = sorted(x["name"] for x in mail.get("cookies", []))
    t.check("the identity provider's cookies come with the hand-over, a third site's do not", names == ["flow", "sid"] and mail.get("extra_sites") == ["idp.example"],
            (names, mail.get("extra_sites")))

    # 23. cloud-first holds never go back after 180 s idle
    c = make_cloud()
    h = await in_cloud(c, cookies=[sid])
    h.cloud_first = True
    h.last_command = RC.now() - 200
    wd = asyncio.create_task(c.watchdog())
    await asyncio.sleep(0.6)
    t.check("a cloud-first hold stays after 180 s idle", h.state == "cloud", h.summary())
    h.last_command = RC.now() - RC.CLOUD_FIRST_IDLE_S - 1
    await asyncio.sleep(0.8)
    wd.cancel()
    t.check("and closes as idle_end after 15 min", h.state == "idle" and c.plugin.calls[-1][3] == "idle_end", c.plugin.calls[-1:])

    # 24. A second page of the bot on a live site sees its latest sign-in.
    c = make_cloud()
    h = await in_cloud(c, cookies=[sid])
    first = h.pages["bot1/t1"]
    await first["es"].set_cookies([dict(sid, value="rotated"), dict(sid, name="foreign", domain="unrelated.example")])
    first["partitions"] = {RC.H.cookie_key(sid): "https://www.example.com"}
    await c.run_command(h, cmd("second", "open", "t2"), h.epoch)
    second = h.pages["bot1/t2"]
    jar = await second["es"].cookies()
    t.check("second tab inherits the rotated session, never another site's cookie",
            [(x["name"], x["value"]) for x in jar] == [("sid", "rotated")])
    t.check("partition metadata follows a new tab", second["partitions"] == first["partitions"])
    t.check("another bot does not read the live tab's session",
            await c.cookies_for_new_page(h, "bot2/t3", {"cookies": []}) == [])
    await c.run_command(h, cmd("logout", "logout", "t2"), h.epoch)
    t.check("a signed-out tab never falls back to the stale seed",
            await c.cookies_for_new_page(h, "bot1/t3", {"cookies": [sid]}) == [])

    async def moved():
        h.epoch += 1
        return [sid]
    second["es"].cookies = moved
    before = h.epoch
    await c.run_command(h, cmd("move", "open", "t3"), before)
    t.check("losing the lease cannot install a new page", "bot1/t3" not in h.pages and c.engine.sessions[-1].closed)

    # 25. Only a choice explicitly negotiated by the plugin on the original site stays live.
    for offered, same_site in ((True, True), (False, True), (True, False)):
        c = make_cloud()
        h = await in_cloud(c, cookies=[sid])
        h.cloud_first = True
        es = h.pages["bot1/t1"]["es"]
        if not same_site:
            es.cur = "https://accounts.idp.example/signin"
        await c.run_command(h, dict(cmd("ask", "hand_over"), cloud_choice=offered), h.epoch)
        await asyncio.sleep(.2)
        live = offered and same_site
        t.check(f"choice offered={offered}, same site={same_site}: correct holder",
                bool(c.plugin.results["ask"].get("cloud_choice")) == live and
                (h.state == "cloud") == live and es.closed != live)

    print(f"{t.ok} passed, {t.fail} failed")
    sys.exit(1 if t.fail else 0)


if __name__ == "__main__":
    asyncio.run(main())
