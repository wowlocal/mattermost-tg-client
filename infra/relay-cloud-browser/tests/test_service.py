#!/usr/bin/env python3
"""The cloud service end to end, against a fake plugin and a small fixture site, with the real engine of the tier.

    python tests/test_service.py [--engine macwk|webkit]

Covers: the device socket and the shadow; commit → no takeover before 10 s; unfence; by-need takeover; a bot command
through the executor (acked and answered through the plugin's service routes, runs_on: cloud); the checkpoint after a
command that changed storage; give-back into the mailbox (the final state, route → phone); a site that refuses the
cloud (kept on the phone); a restart with a checkpoint (given back, cloud_restarted); the import filter; tickets.
"""
import argparse
import asyncio
import base64
import hashlib
import hmac
import json
import os
import re
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import aiohttp
from aiohttp import web

HERE = Path(__file__).resolve().parent
SERVICE = HERE.parent / "service" / "relay_cloud.py"
SECRET = "test-secret-" + os.urandom(6).hex()
USER, DEVICE = "u1", "d1"


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def ticket(user=USER, device=DEVICE, ttl=600):
    body = f"v1.{user}.{device}.{int((time.time() + ttl) * 1000)}"
    sig = base64.urlsafe_b64encode(hmac.new(SECRET.encode(), body.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
    return f"{body}.{sig}"


# ---- the fixture site: signed in with a cookie; a button that writes localStorage

SITE_HTML = """<!doctype html><meta name=viewport content="width=device-width"><title>Fixture</title>
<body><h1>%s</h1>%s<button id=b onclick="localStorage.setItem('note', 'cloud-' + Date.now()); this.textContent='saved'">Save note</button>
<article><h2>Mint tea</h2><button>Add to cart</button></article>
<p id=n></p><p id=d></p><script>document.getElementById('n').textContent = localStorage.getItem('note') || 'none';
document.getElementById('d').textContent = 'device: ' + navigator.userAgent + ' | ' + navigator.language + ' | dpr ' + devicePixelRatio +
  ' | webdriver ' + navigator.webdriver;</script></body>"""


async def site_app():
    async def page(req):
        if req.cookies.get("sid") == "good":
            return web.Response(text=SITE_HTML % ("Welcome back", '<a href="/logout">Sign out</a>'), content_type="text/html")
        return web.Response(text=SITE_HTML % ("Please sign in", '<a href="/login">Sign in</a><form><input type=password name=p></form>'),
                            content_type="text/html")
    async def pk(req):
        # a sign-in that asks for a passkey (WebAuthn): the cloud cannot answer it, the phone holds the passkey
        return web.Response(text="""<!doctype html><meta name=viewport content="width=device-width"><title>Passkey</title>
<body><h1>Sign in</h1><button id=pk onclick="navigator.credentials.get({publicKey: {challenge: new Uint8Array(16)}})
  .then(() => this.textContent = 'got it', e => this.textContent = 'refused: ' + e.name)">Use passkey</button></body>""",
                            content_type="text/html")
    app = web.Application()
    app.router.add_get("/app", page)
    app.router.add_get("/pk", pk)
    return app


# ---- the fake plugin: routes with CAS on epoch, acks and results, presence

class FakePlugin:
    def __init__(self):
        self.routes = {}       # site -> {state, device, epoch}
        self.acks, self.results, self.calls = [], {}, []
        self.online = False

    def app(self):
        app = web.Application()
        app.router.add_post("/plugins/org.relaychat.browser/v2/cloud/svc/route", self.route)
        app.router.add_post("/plugins/org.relaychat.browser/v2/cloud/svc/commands/{id}/ack", self.ack)
        app.router.add_post("/plugins/org.relaychat.browser/v2/cloud/svc/commands/{id}/result", self.result)
        app.router.add_get("/plugins/org.relaychat.browser/v2/cloud/svc/presence", self.presence)
        return app

    def check(self, req):
        if req.headers.get("X-Relay-Cloud-Secret") != SECRET:
            raise web.HTTPUnauthorized()

    async def route(self, req):
        self.check(req)
        b = await req.json()
        self.calls.append(b)
        r = self.routes.setdefault(b["site"], {"site": b["site"], "state": "phone", "device": DEVICE, "epoch": 0})
        if b["from_epoch"] != r["epoch"]:
            return web.json_response({"route": r}, status=409)
        r.update({"state": b["to"], "device": b["device"], "epoch": r["epoch"] + 1, "reason": b.get("reason"), "failed": b.get("failed")})
        return web.json_response({"route": r})

    async def ack(self, req):
        self.check(req)
        b = await req.json()
        self.acks.append((req.match_info["id"], b))
        return web.json_response({"ok": True, "remaining_ms": 60000})

    async def result(self, req):
        self.check(req)
        self.results[req.match_info["id"]] = await req.json()
        return web.Response(status=204)

    async def presence(self, req):
        self.check(req)
        return web.json_response({"online": self.online, "last_seen": 0})


async def start_app(app, port):
    runner = web.AppRunner(app)
    await runner.setup()
    await web.TCPSite(runner, "127.0.0.1", port).start()
    return runner


def start_service(engine, port, plugin_port, state):
    sf = Path(state) / "secret"
    sf.write_text(SECRET)
    env = dict(os.environ)
    env["PYTHONUNBUFFERED"] = "1"
    env["RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS"] = "127.0.0.1"      # the fixture site is on loopback (netpolicy.py)
    with open(Path(state) / "service.log", "a") as log:
        return subprocess.Popen([sys.executable, str(SERVICE), "--tier", "reliable" if engine == "macwk" else "standard", "--engine", engine,
                                 "--port", str(port), "--plugin-url", f"http://127.0.0.1:{plugin_port}", "--secret-file", str(sf),
                                 "--state-dir", str(Path(state) / "st")], stdout=log, stderr=subprocess.STDOUT, env=env)


async def wait_health(port, timeout=40):
    end = time.time() + timeout
    async with aiohttp.ClientSession() as s:
        while time.time() < end:
            try:
                async with s.get(f"http://127.0.0.1:{port}/health") as r:
                    if r.status == 200:
                        return await r.json()
            except Exception:
                pass
            await asyncio.sleep(0.3)
    raise RuntimeError("service did not start")


def event(action, task="t1", **args):
    return {"id": f"c{int(time.time()*1e6)}", "action": action, "args": json.dumps(args), "bot_user_id": "bot1",
            "bot_username": "vitalik", "bot_display_name": "Vitalik", "channel_id": "ch1", "contract_version": 2,
            "deadline": int((time.time() + 60) * 1000), "task": task}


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


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--engine", default="macwk")
    a = ap.parse_args()
    t = T()
    state = tempfile.mkdtemp(prefix="relay-cloud-test-")
    sport, pport, cport = free_port(), free_port(), free_port()
    plugin = FakePlugin()
    runners = [await start_app(await site_app(), sport), await start_app(plugin.app(), pport)]
    svc = start_service(a.engine, cport, pport, state)
    base = f"http://127.0.0.1:{cport}"
    site = "127.0.0.1"
    url = f"http://127.0.0.1:{sport}/app"
    H = {"X-Relay-Cloud-Secret": SECRET}
    try:
        health = await wait_health(cport)
        t.check("service up", health.get("ok"), health)
        async with aiohttp.ClientSession() as http:
            # tickets
            async with http.get(f"{base}/v1/mailbox/{site}?ticket=v1.u1.d1.9999999999999.bad") as r:
                t.check("a forged ticket is refused", r.status == 401, r.status)
            async with http.post(f"{base}/v1/committed", json={}) as r:
                t.check("a call without the secret is refused", r.status == 401, r.status)
            # the device streams the page (signed in)
            ws = await http.ws_connect(f"{base}/v1/devices/ws?ticket={ticket()}")
            sig = {"logoutAffordance": True, "loginAffordance": False, "passwordField": False}
            d = {"url": url, "cookies_up": [{"key": "sid|127.0.0.1|/", "name": "sid", "value": "good", "domain": "127.0.0.1", "path": "/",
                                             "secure": False, "httpOnly": True, "session": True, "hostOnly": True},
                                            {"key": "x|other.example|/", "name": "x", "value": "1", "domain": "other.example", "path": "/",
                                             "secure": False, "httpOnly": False, "session": True}],
                 "origins": {f"http://127.0.0.1:{sport}": {"localStorage_full": {"note": "phone-1"}},
                             "http://other.example": {"localStorage_full": {"leak": "1"}}},
                 "phoneSignature": sig, "pageState": {"scrollY": 0}, "viewport": {"width": 402, "height": 874},
                 # the phone page's device profile (Android: cloud-profile.js): ordinary emulation only, plus fields the
                 # cloud must drop (it never poses as the phone's hardware)
                 "deviceProfile": {"ua": "Mozilla/5.0 (Linux; Android 16; RelayTest) Mobile", "languages": ["ru-RU", "ru"],
                                   "tz": "Europe/Moscow", "screen": {"width": 412, "height": 915}, "dpr": 3,
                                   "hardwareConcurrency": 64, "gl": {"renderer": "Fake GPU"}}}
            await ws.send_str(json.dumps({"t": "sync", "site": site, "page": "bot1/t1", "seq": 1, "full": True, "d": d}))
            m = json.loads((await ws.receive()).data)
            t.check("sync acked", m.get("t") == "synced" and m.get("seq") == 1, m)
            await ws.send_str(json.dumps({"t": "sync", "site": site, "page": "bot1/t1", "seq": 3, "base": 2, "d": {}}))
            m = json.loads((await ws.receive()).data)
            t.check("a delta on the wrong base asks for a full sync", m.get("t") == "need_full", m)

            # commit, then unfence within 10 s: nothing moves
            plugin.routes[site] = {"site": site, "state": "committed", "device": DEVICE, "epoch": 1}
            task = {"bot": "bot1", "task": "t1", "title": "fixture", "url": url}
            await http.post(f"{base}/v1/committed", json={"user_id": USER, "site": site, "epoch": 1, "device": DEVICE,
                                                          "hide_at": time.time() * 1000, "tasks": [task]}, headers=H)
            await http.post(f"{base}/v1/need", json={"user_id": USER, "site": site, "epoch": 1}, headers=H)
            await asyncio.sleep(3)
            t.check("no takeover in the first 10 s, even with a command waiting", plugin.routes[site]["state"] == "committed", plugin.routes[site])
            await http.post(f"{base}/v1/unfenced", json={"user_id": USER, "site": site, "epoch": 1}, headers=H)
            plugin.routes[site] = {"site": site, "state": "phone", "device": DEVICE, "epoch": 2}
            await asyncio.sleep(8)
            t.check("unfenced: still the phone's after 11 s", plugin.routes[site]["state"] == "phone", plugin.routes[site])

            # commit with need, hide 11 s ago: takeover
            plugin.routes[site] = {"site": site, "state": "committed", "device": DEVICE, "epoch": 3}
            t0 = time.time()
            await http.post(f"{base}/v1/committed", json={"user_id": USER, "site": site, "epoch": 3, "device": DEVICE,
                                                          "hide_at": (time.time() - 11) * 1000, "tasks": [task]}, headers=H)
            await http.post(f"{base}/v1/need", json={"user_id": USER, "site": site, "epoch": 3}, headers=H)
            for _ in range(80):
                if plugin.routes[site]["state"] == "cloud":
                    break
                await asyncio.sleep(0.25)
            took = time.time() - t0
            t.check("takeover by need", plugin.routes[site]["state"] == "cloud", plugin.routes[site])
            print(f"       takeover took {took:.2f} s")
            # a bot command runs in the cloud
            ep = plugin.routes[site]["epoch"]
            # The signed-in page also has Sign out. The index order differs between WebKit
            # engines and viewports. Use only a unique button in the observation we just got.
            save_index = None
            for action, structured in (("snapshot", False), ("snapshot", True), ("click", True)):
                if action == "click" and save_index is None:
                    break
                kw = {"index": save_index} if action == "click" else {}
                if structured:
                    kw["structured"] = True
                e = event(action, **kw)
                await http.post(f"{base}/v1/commands", json={"user_id": USER, "site": site, "epoch": ep, "command": e}, headers=H)
                for _ in range(80):
                    if e["id"] in plugin.results:
                        break
                    await asyncio.sleep(0.25)
                res = plugin.results.get(e["id"]) or {}
                t.check(f"{action} answered from the cloud", res.get("runs_on") == "cloud", json.dumps(res)[:200])
                if not structured:
                    t.check("legacy read still returns text only", res.get("observation") and "observation_data" not in res)
                    continue
                data = res.get("observation_data") or {}
                rows = data.get("elements") or []
                t.check(f"{action} returns a structured page", data.get("version") == 1 and data.get("visible_text") and rows)
                t.check(f"{action} retains the product context", any(
                    row.get("label") == "Add to cart" and (row.get("context") or {}).get("title") == "Mint tea" for row in rows))
                if action == "snapshot":
                    t.check("the cloud page is signed in (the phone's cookie)", "Welcome back" in (res.get("observation") or ""), (res.get("observation") or "")[:160])
                    t.check("the shadow's storage reached the page", "phone-1" in (res.get("observation") or ""), "")
                    obs = res.get("observation") or ""
                    matches = re.findall(r"^\*?\[(\d+)\]<button>Save note</button>$", obs, re.MULTILINE)
                    t.check("one visible Save note button", len(matches) == 1, matches)
                    if len(matches) == 1:
                        save_index = int(matches[0])
                        t.check("text and structured indexes agree", [el["index"] for el in rows if el.get("label") == "Save note"] == [save_index])
                    detail = obs[obs.find("device:"):][:160]
                    t.check("the cloud page has the phone's UA", "RelayTest" in obs, detail)
                    if a.engine != "macwk":
                        t.check("Playwright has the phone's language and DPR", "| ru" in obs and "dpr 3" in obs, detail)
                        t.check("the cloud page does not hide automation", "webdriver true" in obs, detail)
                else:
                    t.check("Save note ran on the expected page", res.get("ok") and "<button>saved</button>" in (res.get("observation") or "")
                            and (res.get("url") or "").endswith("/app"), res.get("outcome"))
            t.check("acks came with the tier's device and the epoch", all(b.get("device", "").startswith("cloud:") and b.get("epoch") == ep for _, b in plugin.acks), plugin.acks[-1:])
            async with http.get(f"{base}/v1/status?user_id={USER}", headers=H) as r:
                st = await r.json()
            async with http.get(f"{base}/v1/status?user_id=someone-else", headers=H) as r:
                other = await r.json()
            t.check("status events carry their person and are filtered by user_id",
                    st.get("events") and all(e.get("user") == USER for e in st["events"]) and not other.get("events"),
                    (len(st.get("events") or []), len(other.get("events") or [])))
            ck = list((Path(state) / "st" / "box").glob("ckpt-*.bin"))
            t.check("a checkpoint after the command that saved a note", len(ck) == 1, [p.name for p in ck])

            # give back: the mailbox has the final state, the route goes to the phone
            await http.post(f"{base}/v1/giveback", json={"user_id": USER, "site": site, "epoch": plugin.routes[site]["epoch"],
                                                         "device": DEVICE, "reason": "person"}, headers=H)
            for _ in range(80):
                if plugin.routes[site]["state"] == "phone":
                    break
                await asyncio.sleep(0.25)
            t.check("given back to the phone", plugin.routes[site]["state"] == "phone" and plugin.routes[site]["device"] == DEVICE, plugin.routes[site])
            async with http.get(f"{base}/v1/mailbox/{site}?ticket={ticket()}") as r:
                mail = await r.json() if r.status == 200 else {}
            names = {c["name"] for c in mail.get("cookies", [])}
            notes = [v.get("localStorage", {}).get("note") for v in (mail.get("origins") or {}).values()]
            t.check("the mailbox has the site's cookie", "sid" in names, names)
            t.check("the import filter kept the other site out", "x" not in names and not any("other.example" in o for o in (mail.get("origins") or {})), names)
            t.check("the cloud's storage change is in the mailbox", any((n or "").startswith("cloud-") for n in notes), notes)
            t.check("the page's URL is in the mailbox", any(p.get("url", "").endswith("/app") for p in mail.get("pages", [])), mail.get("pages"))
            t.check("the mailbox has the page's url and hosts", (mail.get("url") or "").endswith("/app") and "127.0.0.1" in (mail.get("hosts") or []),
                    (mail.get("url"), mail.get("hosts")))
            async with http.post(f"{base}/v1/mailbox/{site}/ack?ticket={ticket()}", json={"epoch": (mail.get("epoch") or 0) - 1}) as r:
                pass
            async with http.get(f"{base}/v1/mailbox/{site}?ticket={ticket()}") as r:
                t.check("an ack of another epoch keeps the mailbox", r.status == 200, r.status)
            async with http.post(f"{base}/v1/mailbox/{site}/ack?ticket={ticket()}", json={"epoch": mail.get("epoch")}) as r:
                pass
            async with http.get(f"{base}/v1/mailbox/{site}?ticket={ticket()}") as r:
                t.check("the mailbox is empty after the ack", r.status == 404, r.status)

            # cloud-first (docs/relay-cloud-first.md): a start the plugin committed waits for the phone's seed, opens a
            # fresh page with the phone's cookie and no address, and the held open navigates there in the cloud
            fsite, furl = site, url
            fep = plugin.routes[fsite]["epoch"] + 1
            plugin.routes[fsite] = {"site": fsite, "state": "committed", "device": "", "epoch": fep}
            t0 = time.time()
            await http.post(f"{base}/v1/committed", json={"user_id": USER, "site": fsite, "epoch": fep, "device": "", "need": True,
                                                          "hide_at": (time.time() - 10) * 1000, "cloud_first": True, "fresh": ["bot1/f1"],
                                                          "seed_wait_ms": 2500, "tasks": [{"bot": "bot1", "task": "f1", "url": furl}]}, headers=H)
            await asyncio.sleep(0.8)
            t.check("a cloud-first start waits for the seed", plugin.routes[fsite]["state"] == "committed", plugin.routes[fsite])
            seed = {"epoch": fep, "applied_gen": 0, "cookies": [{"name": "sid", "value": "good", "domain": "127.0.0.1", "path": "/",
                                                               "secure": False, "httpOnly": True, "session": True, "hostOnly": True}]}
            seed["deviceProfile"] = dict(d["deviceProfile"], ua="RelaySeedTest/1.0", languages=["fr-FR", "fr"], dpr=2)
            async with http.post(f"{base}/v1/seed/{fsite}?ticket={ticket()}", json=seed) as r:
                ans = await r.json()
            t.check("the seed is taken", r.status == 200 and ans.get("cookies", 0) >= 1, (r.status, ans))
            for _ in range(80):
                if plugin.routes[fsite]["state"] == "cloud":
                    break
                await asyncio.sleep(0.25)
            t.check("taken over right after the seed", plugin.routes[fsite]["state"] == "cloud", plugin.routes[fsite])
            print(f"       cloud-first start (seed after 0.8 s) took {time.time() - t0:.2f} s")
            e = event("open", task="f1", url=furl)
            await http.post(f"{base}/v1/commands", json={"user_id": USER, "site": fsite, "epoch": plugin.routes[fsite]["epoch"], "command": e}, headers=H)
            for _ in range(80):
                if e["id"] in plugin.results:
                    break
                await asyncio.sleep(0.25)
            res = plugin.results.get(e["id"]) or {}
            t.check("the open ran in the cloud, signed in with the phone's cookie", res.get("runs_on") == "cloud" and
                    "Welcome back" in json.dumps(res), json.dumps(res)[:300])
            if a.engine != "macwk":
                obs = res.get("observation") or ""
                t.check("fresh start used the seeding device before opening the site",
                        "RelaySeedTest" in obs and "| fr" in obs and "dpr 2" in obs, obs[-160:])
            async with http.post(f"{base}/v1/seed/{fsite}?ticket={ticket()}", json=seed) as r:
                t.check("a seed after the takeover is refused", r.status == 409, r.status)
            await http.post(f"{base}/v1/giveback", json={"user_id": USER, "site": fsite, "epoch": plugin.routes[fsite]["epoch"],
                                                         "device": "", "reason": "handover"}, headers=H)
            for _ in range(80):
                if plugin.routes[fsite]["state"] == "phone":
                    break
                await asyncio.sleep(0.25)
            async with http.get(f"{base}/v1/mailbox/{fsite}?ticket={ticket()}") as r:
                fmail = await r.json() if r.status == 200 else {}
            t.check("the hand-over's mailbox has the cookie and a generation", "sid" in {c["name"] for c in fmail.get("cookies", [])} and fmail.get("gen"),
                    (fmail.get("cookies"), fmail.get("gen")))

            # a site that refuses the cloud (the phone was signed in, the cloud is not): kept on the phone
            await ws.send_str(json.dumps({"t": "sync", "site": site, "page": "bot1/t2", "seq": 1, "full": True,
                                          "d": {**d, "cookies_up": [], "url": url}}))
            await ws.receive()
            plugin.routes[site] = {"site": site, "state": "committed", "device": DEVICE, "epoch": 10}
            await http.post(f"{base}/v1/committed", json={"user_id": USER, "site": site, "epoch": 10, "device": DEVICE,
                                                          "hide_at": (time.time() - 11) * 1000,
                                                          "tasks": [{"bot": "bot1", "task": "t2", "url": url}]}, headers=H)
            await http.post(f"{base}/v1/need", json={"user_id": USER, "site": site, "epoch": 10}, headers=H)
            for _ in range(80):
                if plugin.routes[site]["state"] == "phone":
                    break
                await asyncio.sleep(0.25)
            t.check("a site the cloud is signed out of stays on the phone", plugin.routes[site].get("failed") == "refused", plugin.routes[site])

            # a synced file: URL (or one outside the site) is never opened: the takeover has nothing to open
            await ws.send_str(json.dumps({"t": "sync", "site": site, "page": "bot1/t5", "seq": 1, "full": True,
                                          "d": {**d, "url": "file:///etc/hosts"}}))
            await ws.receive()
            plugin.routes[site] = {"site": site, "state": "committed", "device": DEVICE, "epoch": 15}
            await http.post(f"{base}/v1/committed", json={"user_id": USER, "site": site, "epoch": 15, "device": DEVICE,
                                                          "hide_at": (time.time() - 11) * 1000,
                                                          "tasks": [{"bot": "bot1", "task": "t5", "url": "http://other.example/"}]}, headers=H)
            await http.post(f"{base}/v1/need", json={"user_id": USER, "site": site, "epoch": 15}, headers=H)
            for _ in range(80):
                if plugin.routes[site]["state"] == "phone":
                    break
                await asyncio.sleep(0.25)
            async with http.get(f"{base}/v1/status?user_id={USER}", headers=H) as r:
                st = await r.json()
            t.check("a file: URL from the device is never opened", plugin.routes[site]["state"] == "phone"
                    and not any(p.get("task") == "t5" for p in st.get("pages", [])), plugin.routes[site])

            # a page that asks for a passkey: the bot's step answers needs_person and the site goes back (handover)
            pk_url = f"http://127.0.0.1:{sport}/pk"
            await ws.send_str(json.dumps({"t": "sync", "site": site, "page": "bot1/pk", "seq": 1, "full": True,
                                          "d": {**d, "url": pk_url, "phoneSignature": None}}))
            await ws.receive()
            plugin.routes[site] = {"site": site, "state": "committed", "device": DEVICE, "epoch": 50}
            await http.post(f"{base}/v1/committed", json={"user_id": USER, "site": site, "epoch": 50, "device": DEVICE,
                                                          "hide_at": (time.time() - 11) * 1000,
                                                          "tasks": [{"bot": "bot1", "task": "pk", "url": pk_url}]}, headers=H)
            await http.post(f"{base}/v1/need", json={"user_id": USER, "site": site, "epoch": 50}, headers=H)
            for _ in range(80):
                if plugin.routes[site]["state"] == "cloud":
                    break
                await asyncio.sleep(0.25)
            ep = plugin.routes[site]["epoch"]
            e = event("snapshot", task="pk")
            await http.post(f"{base}/v1/commands", json={"user_id": USER, "site": site, "epoch": ep, "command": e}, headers=H)
            for _ in range(80):
                if e["id"] in plugin.results:
                    break
                await asyncio.sleep(0.25)
            obs = (plugin.results.get(e["id"]) or {}).get("observation") or ""
            m = re.search(r"\[(\d+)\][^\n]*Use passkey", obs)
            e = event("click", task="pk", index=int(m.group(1)) if m else 1)
            await http.post(f"{base}/v1/commands", json={"user_id": USER, "site": site, "epoch": ep, "command": e}, headers=H)
            for _ in range(80):
                if e["id"] in plugin.results:
                    break
                await asyncio.sleep(0.25)
            res = plugin.results.get(e["id"]) or {}
            t.check("a passkey request in the cloud answers needs_person with a hand-over",
                    res.get("error") == "needs_person" and res.get("handover_kind") == "passkey" and res.get("handover_id"), json.dumps(res)[:300])
            for _ in range(40):
                if plugin.routes[site]["state"] == "phone":
                    break
                await asyncio.sleep(0.25)
            t.check("the passkey page goes back to the phone (handover)", plugin.routes[site]["state"] == "phone"
                    and plugin.routes[site].get("reason") == "handover", plugin.routes[site])

            # restart with a checkpoint: given back with cloud_restarted
            await ws.send_str(json.dumps({"t": "sync", "site": site, "page": "bot1/t1", "seq": 9, "full": True, "d": d}))
            await ws.receive()
            plugin.routes[site] = {"site": site, "state": "committed", "device": DEVICE, "epoch": 20}
            await http.post(f"{base}/v1/committed", json={"user_id": USER, "site": site, "epoch": 20, "device": DEVICE,
                                                          "hide_at": (time.time() - 11) * 1000, "tasks": [task]}, headers=H)
            await http.post(f"{base}/v1/need", json={"user_id": USER, "site": site, "epoch": 20}, headers=H)
            for _ in range(80):
                if plugin.routes[site]["state"] == "cloud":
                    break
                await asyncio.sleep(0.25)
            await ws.close()
        svc.send_signal(signal.SIGKILL)
        svc.wait()
        svc = start_service(a.engine, cport, pport, state)
        await wait_health(cport)
        for _ in range(40):
            if plugin.routes[site]["state"] == "phone":
                break
            await asyncio.sleep(0.25)
        t.check("after a crash the site goes back to the phone (cloud_restarted)",
                plugin.routes[site]["state"] == "phone" and plugin.routes[site].get("failed") == "cloud_restarted", plugin.routes[site])
        async with aiohttp.ClientSession() as http:
            async with http.get(f"{base}/v1/mailbox/{site}?ticket={ticket()}") as r:
                t.check("the checkpoint is in the mailbox", r.status == 200, r.status)
            # after the restart: a site the plugin still routes to this tier, with no checkpoint, goes back when the
            # plugin asks for it (a Bring back) instead of staying in the cloud for good
            other = "orphan.example"
            plugin.routes[other] = {"site": other, "state": "cloud", "device": "cloud:x", "epoch": 31}
            await http.post(f"{base}/v1/giveback", json={"user_id": USER, "site": other, "epoch": 31, "device": DEVICE,
                                                         "reason": "person"}, headers=H)
            for _ in range(40):
                if plugin.routes[other]["state"] == "phone":
                    break
                await asyncio.sleep(0.25)
            t.check("a giveback for a site this process does not hold goes back (cloud_restarted)",
                    plugin.routes[other]["state"] == "phone" and plugin.routes[other].get("failed") == "cloud_restarted", plugin.routes[other])
            # a committed site this process never heard of: the need carries the committed body, and it is taken over
            plugin.routes[site] = {"site": site, "state": "committed", "device": DEVICE, "epoch": 40}
            await http.post(f"{base}/v1/need", json={"user_id": USER, "site": site, "epoch": 40, "device": DEVICE, "need": True,
                                                     "hide_at": (time.time() - 11) * 1000, "tasks": [task]}, headers=H)
            for _ in range(80):
                if plugin.routes[site]["state"] in ("cloud", "phone") and plugin.routes[site]["epoch"] > 40:
                    break
                await asyncio.sleep(0.25)
            t.check("a need with the committed body is taken over after a restart", plugin.routes[site]["epoch"] > 40
                    and plugin.routes[site]["state"] in ("cloud", "phone"), plugin.routes[site])
    finally:
        svc.send_signal(signal.SIGTERM)
        try:
            svc.wait(10)
        except Exception:
            svc.kill()
        for r in runners:
            await r.cleanup()
    print(f"{t.ok} passed, {t.fail} failed (log: {state}/service.log)")
    sys.exit(1 if t.fail else 0)


if __name__ == "__main__":
    asyncio.run(main())
