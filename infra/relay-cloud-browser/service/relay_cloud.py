#!/usr/bin/env python3
"""Relay cloud browser: one tier of the cloud side of the hand-off (docs/relay-cloud-handoff.md, the wire in
docs/relay-cloud-wire.md). One process per tier:

    relay_cloud.py --tier reliable --engine macwk  --port 8976   # macOS, the app's own executor (macwk_engine)
    relay_cloud.py --tier standard --engine webkit --port 8975   # Linux, Playwright WebKit (WPE)

It keeps, per person and site: the **shadow** (the phone's page state, streamed as deltas while Relay is open), the
**hold** (committed → moving → cloud → back to the phone, as the plugin's route says; the plugin owns the route), the
cloud's **pages** (one engine session per task page) running the bot's commands, **checkpoints** after every command
that changed cookies or storage, and the **mailbox** the phone takes the final state from.

Auth: the plugin's calls carry X-Relay-Cloud-Secret; devices carry the plugin's ticket (HMAC of user, device, expiry).
Never logs cookie, storage or typed values: names, counts, sizes, timings only.
"""
import argparse
import asyncio
import base64
import hashlib
import hmac
import json
import os
import secrets
import time
from pathlib import Path
from urllib.parse import urlparse

import aiohttp
from aiohttp import WSMsgType, web
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

import engines as E
import handoff as H

MIN_SINCE_HIDE_S = 10.0       # no takeover sooner than this after the hide (Notification Center, a quick switch)
NO_NEED_TAKEOVER_S = 60.0     # a committed site with no command waiting is taken over after this anyway
IDLE_GIVEBACK_S = 180.0       # a cloud site with no command for this long goes back to the phone
HB_TIMEOUT_S = 3.0            # the phone's heartbeat on the device socket
STEP_WAIT_S = 20.0            # a give-back waits this long for the running step
BUDGET_PER_MIN = 256 << 10    # sync bytes per origin per minute
BUDGET_TOTAL = 2 << 20        # shadow bytes per origin
CAP_PER_PERSON = 6
CAP_PER_SERVICE = 24


def now():
    return time.time()


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


# ------------------------------------------------------------------------------------------------ auth and storage

class Auth:
    def __init__(self, secret):
        self.secret = secret.encode()

    def check_secret(self, req):
        got = req.headers.get("X-Relay-Cloud-Secret", "")
        if not self.secret or not hmac.compare_digest(got.encode(), self.secret):
            raise web.HTTPUnauthorized(text="secret")

    def ticket(self, req):
        """→ (user_id, device_id) from the plugin's ticket: v1.<user>.<device>.<exp_ms>.<sig>."""
        t = req.query.get("ticket") or req.headers.get("X-Relay-Cloud-Ticket", "")
        parts = t.split(".")
        if len(parts) != 5 or parts[0] != "v1":
            raise web.HTTPUnauthorized(text="ticket")
        body = ".".join(parts[:4])
        sig = base64.urlsafe_b64encode(hmac.new(self.secret, body.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
        if not hmac.compare_digest(sig, parts[4]):
            raise web.HTTPUnauthorized(text="ticket")
        try:
            if int(parts[3]) < now() * 1000:
                raise web.HTTPUnauthorized(text="ticket expired")
        except ValueError:
            raise web.HTTPUnauthorized(text="ticket")
        return parts[1], parts[2]


class Store:
    """Checkpoints and the mailbox on disk, sealed at rest with a key derived from the service secret."""

    def __init__(self, root, secret):
        self.root = Path(root)
        (self.root / "box").mkdir(parents=True, exist_ok=True)
        os.chmod(self.root, 0o700)
        self.aead = AESGCM(hashlib.sha256(b"relay-cloud-store|" + secret.encode()).digest())

    def _path(self, kind, user, site):
        name = hashlib.sha256(f"{user}|{site}".encode()).hexdigest()[:32]
        return self.root / "box" / f"{kind}-{name}.bin"

    def put(self, kind, user, site, obj):
        n = os.urandom(12)
        data = n + self.aead.encrypt(n, json.dumps(obj).encode(), f"{kind}|{user}|{site}".encode())
        p = self._path(kind, user, site)
        tmp = p.with_suffix(".tmp")
        tmp.write_bytes(data)
        os.chmod(tmp, 0o600)
        tmp.replace(p)

    def get(self, kind, user, site):
        p = self._path(kind, user, site)
        if not p.exists():
            return None
        data = p.read_bytes()
        try:
            return json.loads(self.aead.decrypt(data[:12], data[12:], f"{kind}|{user}|{site}".encode()))
        except Exception:
            return None

    def drop(self, kind, user, site):
        self._path(kind, user, site).unlink(missing_ok=True)

    def all(self, kind):
        """Every (user, site, obj) of a kind written with put_indexed (the index file names user and site)."""
        out = []
        for idx in sorted((self.root / "box").glob(f"{kind}-*.idx")):
            try:
                meta = json.loads(idx.read_text())
            except Exception:
                continue
            obj = self.get(kind, meta["user"], meta["site"])
            if obj is not None:
                out.append((meta["user"], meta["site"], obj))
        return out

    def put_indexed(self, kind, user, site, obj):
        self.put(kind, user, site, obj)
        self._path(kind, user, site).with_suffix(".idx").write_text(json.dumps({"user": user, "site": site}))

    def drop_indexed(self, kind, user, site):
        self.drop(kind, user, site)
        self._path(kind, user, site).with_suffix(".idx").unlink(missing_ok=True)


class Plugin:
    """The plugin's service-facing routes (/v2/cloud/svc/...), with the secret."""

    def __init__(self, base, secret):
        self.base = base.rstrip("/")
        self.secret = secret
        self.http = None

    async def start(self):
        self.http = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=25))

    async def call(self, method, path, body=None):
        url = f"{self.base}/plugins/org.relaychat.browser{path}"
        try:
            async with self.http.request(method, url, json=body, headers={"X-Relay-Cloud-Secret": self.secret}) as r:
                text = await r.text()
                try:
                    data = json.loads(text) if text else {}
                except Exception:
                    data = {"raw": text[:200]}
                return r.status, data
        except Exception as e:
            return 0, {"error": type(e).__name__}

    async def route(self, user, site, from_epoch, to, device, tier, reason, failed=None):
        body = {"user_id": user, "site": site, "from_epoch": from_epoch, "to": to, "device": device, "tier": tier, "reason": reason}
        if failed:
            body["failed"] = failed
        return await self.call("POST", "/v2/cloud/svc/route", body)

    async def ack(self, cid, device, epoch):
        return await self.call("POST", f"/v2/cloud/svc/commands/{cid}/ack", {"device": device, "epoch": epoch})

    async def result(self, cid, result):
        return await self.call("POST", f"/v2/cloud/svc/commands/{cid}/result", result)

    async def presence(self, user):
        st, r = await self.call("GET", f"/v2/cloud/svc/presence?user_id={user}")
        return r if st == 200 else {"online": True}      # unknown: assume online (never take over on a guess)


# ------------------------------------------------------------------------------------------------ shadows and holds

class Shadow:
    """The phone's state of one site, kept current by deltas (per page: url, page state, signature)."""

    def __init__(self, user, site):
        self.user, self.site = user, site
        self.cookies = {}          # wire key -> cookie
        self.origins = {}          # origin -> {localStorage, sessionStorage, indexedDB, cacheStorage}
        self.pages = {}            # "bot/task" -> {url, pageState, phoneSignature, viewport, seq}
        self.hosts = set()
        self.last_sync = 0.0
        self.bytes_window = {}     # origin -> [(t, bytes)]
        self.over_budget = {}      # origin -> detail

    def merge(self, page, d, full, nbytes):
        if full:
            # a full sync carries every cookie of the page's hosts: the site's cookies are one jar on the phone
            self.cookies = {}
        for c in d.get("cookies_up") or []:
            k = c.pop("key", None) or H.cookie_wire_key(c)
            if H.in_site(c, self.site) or not self.site:
                self.cookies[k] = c
        for k in d.get("cookies_del") or []:
            self.cookies.pop(k, None)
        for o, od in (d.get("origins") or {}).items():
            if not H.origin_in_site(o, self.site):
                continue                                   # the import filter starts here
            cur = self.origins.setdefault(o, {"localStorage": {}, "sessionStorage": {}, "indexedDB": [], "cacheStorage": []})
            for area, sk, dk in (("localStorage", "ls_set", "ls_del"), ("sessionStorage", "ss_set", "ss_del")):
                if od.get(area + "_full") is not None:
                    cur[area] = dict(od[area + "_full"])
                cur[area].update(od.get(sk) or {})
                for k in od.get(dk) or []:
                    cur[area].pop(k, None)
            for big in ("indexedDB", "cacheStorage", "idbSkipped", "cacheSkipped", "nonExtractableKeys"):
                if big in od:
                    cur[big] = od[big]
            win = [(t, b) for t, b in self.bytes_window.get(o, []) if now() - t < 60] + [(now(), nbytes)]
            self.bytes_window[o] = win
            size = len(json.dumps(cur))
            if sum(b for _, b in win) > BUDGET_PER_MIN or size > BUDGET_TOTAL:
                self.over_budget[o] = f"{sum(b for _, b in win) >> 10} KB in a minute, {size >> 10} KB held"
        pg = self.pages.setdefault(page, {})
        for k in ("url", "pageState", "phoneSignature", "phoneProbe", "viewport", "observed"):
            if k in d:
                pg[k] = d[k]
        for h in d.get("hosts") or []:
            if H.host_in_site(h, self.site):
                self.hosts.add(h)
        self.last_sync = now()

    def bundle(self):
        return {"cookies": list(self.cookies.values()), "origins": self.origins, "hosts": sorted(self.hosts)}


class Hold:
    """One site of one person on this tier: what the plugin's route says, and the cloud's pages for it."""

    def __init__(self, user, site):
        self.user, self.site = user, site
        self.state = "idle"        # idle | committed | moving | cloud | returning
        self.epoch = 0
        self.device = ""
        self.hide_at = 0.0
        self.tasks = []            # [{bot, task, title, url, ...}]
        self.need = False
        self.eval = {}             # page -> {trusted, origins}
        self.pages = {}            # "bot/task" -> {es, lock, last, partitions, queue}
        self.last_command = 0.0
        self.busy = asyncio.Lock()
        self.reason = ""
        self.jar = None            # the person's last state of this site (the cloud jar)

    def summary(self):
        return {"site": self.site, "state": self.state, "epoch": self.epoch, "pages": sorted(self.pages),
                "since_hide_s": round(now() - self.hide_at, 1) if self.hide_at else None,
                "need": self.need, "idle_s": round(now() - self.last_command, 1) if self.last_command else None}


class Device:
    def __init__(self, user, device):
        self.user, self.device = user, device
        self.ws = None
        self.last_hb = 0.0
        self.closed_at = None
        self.state = None


# ------------------------------------------------------------------------------------------------ the service

class Cloud:
    def __init__(self, args):
        self.args = args
        secret = Path(args.secret_file).read_text().strip() if args.secret_file else os.environ.get("RELAY_CLOUD_SECRET", "")
        if not secret:
            raise SystemExit("no service secret (--secret-file or RELAY_CLOUD_SECRET)")
        self.tier = args.tier
        self.device_name = f"cloud:{args.tier}"
        self.auth = Auth(secret)
        self.store = Store(args.state_dir, secret)
        self.plugin = Plugin(args.plugin_url, secret)
        self.shadows = {}          # (user, site) -> Shadow
        self.holds = {}            # (user, site) -> Hold
        self.devices = {}          # (user, device) -> Device
        self.engine = None
        self.events = []

    # ---- lifecycle

    async def start(self, app):
        await self.plugin.start()
        if self.args.engine == "macwk":
            self.engine = await E.MacWKEngine().start()
        else:
            from playwright.async_api import async_playwright
            self.pw = await async_playwright().start()
            self.engine = await E.PlaywrightEngine(self.pw, self.args.engine).start()
        log(f"relay-cloud {self.tier} ({self.args.engine}) on :{self.args.port}; engine up in {self.engine.start_ms} ms")
        app["watch"] = asyncio.create_task(self.watchdog())
        asyncio.create_task(self.give_back_checkpoints())

    async def stop(self, app):
        for h in list(self.holds.values()):
            for key in list(h.pages):
                await self.checkpoint(h, key)

    def note(self, kind, **kw):
        ev = {"t": round(now(), 3), "kind": kind, **kw}
        self.events.append(ev)
        del self.events[:-500]
        log(f"{kind} {json.dumps({k: v for k, v in kw.items() if k not in ('detail',)}, default=str)[:260]}")

    def hold(self, user, site):
        k = (user, site)
        if k not in self.holds:
            self.holds[k] = Hold(user, site)
        return self.holds[k]

    def shadow(self, user, site):
        k = (user, site)
        if k not in self.shadows:
            self.shadows[k] = Shadow(user, site)
        return self.shadows[k]

    def live_pages(self, user=None):
        return sum(len(h.pages) for (u, _), h in self.holds.items() if user is None or u == user)

    # ---- the watchdog: by-need takeover, the no-commit case, idle give-back

    async def watchdog(self):
        while True:
            await asyncio.sleep(0.25)
            t = now()
            for h in list(self.holds.values()):
                if h.busy.locked():
                    continue
                if h.state == "committed":
                    since = t - h.hide_at
                    if since >= MIN_SINCE_HIDE_S and (h.need or since >= NO_NEED_TAKEOVER_S):
                        asyncio.create_task(self.takeover(h, "need" if h.need else "no command in 60 s"))
                elif h.state == "cloud" and h.last_command and t - h.last_command >= IDLE_GIVEBACK_S:
                    asyncio.create_task(self.give_back(h, "idle"))
            # the no-commit case: the phone's socket and heartbeat are gone while it streamed pages; take over only by
            # need (a held command, which the plugin reports with /v1/need) and only when the plugin confirms the
            # person's devices are offline. Here we only mark the device stale; /v1/need acts on it.
            for d in self.devices.values():
                if d.ws is not None and d.last_hb and t - d.last_hb > HB_TIMEOUT_S:
                    d.state = "stale"

    # ---- takeover

    async def takeover(self, h, reason):
        async with h.busy:
            if h.state != "committed":
                return
            if self.live_pages() + len(h.tasks) > CAP_PER_SERVICE or self.live_pages(h.user) + len(h.tasks) > CAP_PER_PERSON:
                await self.plugin.route(h.user, h.site, h.epoch, "phone", h.device, self.tier, "cloud_full", failed="cloud_full")
                h.state = "idle"
                self.note("takeover_refused", site=h.site, why="cloud_full")
                return
            t0 = now()
            st, r = await self.plugin.route(h.user, h.site, h.epoch, "moving", self.device_name, self.tier, reason)
            if st != 200:
                self.note("takeover_lost", site=h.site, status=st)
                h.state = (r.get("route") or {}).get("state", "idle") if isinstance(r, dict) else "idle"
                return
            h.epoch = (r.get("route") or {}).get("epoch", h.epoch + 1)
            h.state = "moving"
            sh = self.shadows.get((h.user, h.site))
            bundle = sh.bundle() if sh and (sh.cookies or sh.origins) else (h.jar or self.store.get("jar", h.user, h.site) or {"cookies": [], "origins": {}})
            refused = None
            opened = []
            for task in h.tasks:
                key = f"{task['bot']}/{task['task']}"
                pg = (sh.pages.get(key) if sh else None) or {}
                # only an http(s) address of the hold's site: the synced URL is the device's word (a file: URL or
                # another host would be read back through frames and the mailbox)
                url = next((u for u in (pg.get("url"), task.get("url")) if H.page_url_in_site(u, h.site)), None)
                if not url:
                    continue
                try:
                    es = await self.engine.open(None, pg.get("viewport") or {"width": 402, "height": 874}, lambda ev: None,
                                                site=h.site)
                    imp = await H.import_state(es, bundle, url, pg.get("pageState"), site=h.site)
                    if imp.get("blocked"):
                        await es.close()
                        refused = imp["blocked"]
                        break
                    chk = await H.check(es, pg.get("phoneSignature"))
                except Exception as e:
                    refused = f"{type(e).__name__}: {str(e)[:120]}"
                    break
                opened.append((key, es, imp))
                if not chk.get("signedIn") and pg.get("phoneSignature") is not None:
                    refused = chk.get("detail")
                    break
            if refused or not opened:
                for _, es, _ in opened:
                    await es.close()
                why = refused or "nothing to open"
                await self.plugin.route(h.user, h.site, h.epoch, "phone", h.device, self.tier, "refused", failed="refused")
                h.state = "idle"
                self.note("kept_on_phone", site=h.site, detail=why, ms=int((now() - t0) * 1000))
                return
            for key, es, imp in opened:
                h.pages[key] = {"es": es, "lock": asyncio.Lock(), "partitions": imp["partitions"], "fp": None}
            st, r = await self.plugin.route(h.user, h.site, h.epoch, "cloud", self.device_name, self.tier, reason)
            if st != 200:
                for key in list(h.pages):
                    await self.close_page(h, key)
                h.state = "idle"
                self.note("takeover_lost", site=h.site, status=st)
                return
            h.epoch = (r.get("route") or {}).get("epoch", h.epoch + 1)
            h.state = "cloud"
            h.last_command = now()
            for key in h.pages:
                await self.checkpoint(h, key)
            self.note("takeover", site=h.site, reason=reason, pages=len(h.pages), ms=int((now() - t0) * 1000),
                      since_hide_ms=int((now() - h.hide_at) * 1000) if h.hide_at else None,
                      timings=[imp["timings"] for _, _, imp in opened])

    # ---- give-back

    async def give_back(self, h, reason, device=None):
        """Finish the running steps, write the final state into the mailbox, close the pages, route → the phone."""
        async with h.busy:
            if h.state != "cloud":
                return
            h.state = "returning"
            t0 = now()
            final = {"site": h.site, "epoch": h.epoch, "pages": [], "cookies": [], "origins": {}, "hosts": []}
            cookies = {}
            for key in list(h.pages):
                p = h.pages[key]
                try:
                    await asyncio.wait_for(p["lock"].acquire(), STEP_WAIT_S)
                    p["lock"].release()
                except asyncio.TimeoutError:
                    pass
                try:
                    st = await H.export_state(p["es"], h.site, p.get("partitions"))
                except Exception as e:
                    self.note("export_failed", site=h.site, page=key, error=type(e).__name__)
                    continue
                bot, task = key.split("/", 1)
                final["pages"].append({"bot": bot, "task": task, "url": st["url"], "title": st.get("title"), "pageState": st["pageState"]})
                for c in st["cookies"]:
                    cookies[H.cookie_wire_key(c)] = c
                final["origins"].update(st["origins"])
            final["cookies"] = list(cookies.values())
            self.store.put_indexed("mail", h.user, h.site, final)
            self.store.put("jar", h.user, h.site, {"cookies": final["cookies"], "origins": final["origins"], "t": now()})
            self.store.drop_indexed("ckpt", h.user, h.site)
            for key in list(h.pages):
                await self.close_page(h, key)
            st, r = await self.plugin.route(h.user, h.site, h.epoch, "phone", device or h.device, self.tier, reason)
            h.epoch = (r.get("route") or {}).get("epoch", h.epoch) if isinstance(r, dict) else h.epoch
            h.state = "idle"
            h.need = False
            sh = self.shadows.get((h.user, h.site))
            if sh:
                sh.cookies, sh.origins = {}, {}                  # the phone re-syncs in full
            self.note("given_back", site=h.site, reason=reason, ms=int((now() - t0) * 1000), pages=len(final["pages"]),
                      route_status=st)

    async def close_page(self, h, key):
        p = h.pages.pop(key, None)
        if p:
            try:
                await p["es"].close()
            except Exception:
                pass

    async def checkpoint(self, h, key):
        """After a command that changed cookies or storage: the site's state on disk (a crash loses nothing)."""
        p = h.pages.get(key)
        if not p:
            return
        try:
            st = await H.export_state(p["es"], h.site, p.get("partitions"))
        except Exception:
            return
        fp = H.fingerprint(st)
        if fp == p.get("fp"):
            return
        p["fp"] = fp
        ck = self.store.get("ckpt", h.user, h.site) or {"site": h.site, "user": h.user, "device": h.device, "epoch": h.epoch,
                                                         "pages": {}, "cookies": {}, "origins": {}}
        bot, task = key.split("/", 1)
        ck["pages"][key] = {"bot": bot, "task": task, "url": st["url"], "pageState": st["pageState"]}
        for c in st["cookies"]:
            ck["cookies"][H.cookie_wire_key(c)] = c
        ck["origins"].update(st["origins"])
        ck["epoch"], ck["device"] = h.epoch, h.device
        self.store.put_indexed("ckpt", h.user, h.site, ck)

    async def give_back_checkpoints(self):
        """At start: sites a crashed or restarted service held go back to the phone from their checkpoints."""
        await asyncio.sleep(1.0)
        for user, site, ck in self.store.all("ckpt"):
            final = {"site": site, "epoch": ck.get("epoch"), "pages": list((ck.get("pages") or {}).values()),
                     "cookies": list((ck.get("cookies") or {}).values()), "origins": ck.get("origins") or {}, "hosts": []}
            self.store.put_indexed("mail", user, site, final)
            st, r = await self.plugin.route(user, site, ck.get("epoch") or 0, "phone", ck.get("device") or "", self.tier,
                                            "cloud_restarted", failed="cloud_restarted")
            self.store.drop_indexed("ckpt", user, site)
            self.note("restart_give_back", site=site, route_status=st)

    # ---- plugin → service

    async def body(self, req):
        self.auth.check_secret(req)
        return await req.json() if req.can_read_body else {}

    async def h_committed(self, req):
        b = await self.body(req)
        h = self.hold(b["user_id"], b["site"])
        if h.state in ("moving", "cloud", "returning"):
            return web.json_response({"ok": True, "state": h.state})
        h.state, h.epoch, h.device = "committed", int(b.get("epoch") or 0), b.get("device") or ""
        h.hide_at = (b.get("hide_at") or now() * 1000) / 1000.0
        h.tasks = b.get("tasks") or []
        h.eval = b.get("eval") or {}
        h.need = bool(b.get("need"))
        self.note("committed", site=h.site, tasks=len(h.tasks), epoch=h.epoch)
        return web.json_response({"ok": True})

    async def h_need(self, req):
        b = await self.body(req)
        h = self.hold(b["user_id"], b["site"])
        if h.state == "committed":
            h.need = True
        elif h.state == "idle" and b.get("no_commit"):
            # the no-commit case (killed, offline): only when the plugin says the person's devices are gone
            p = await self.plugin.presence(h.user)
            if p.get("online"):
                return web.json_response({"ok": False, "detail": "the person's device is online"})
            h.state, h.epoch, h.device = "committed", int(b.get("epoch") or 0), b.get("device") or ""
            h.hide_at = now() - MIN_SINCE_HIDE_S
            h.tasks = b.get("tasks") or h.tasks
            h.need = True
        return web.json_response({"ok": True, "state": h.state})

    async def h_unfenced(self, req):
        b = await self.body(req)
        h = self.hold(b["user_id"], b["site"])
        if h.state == "committed":
            h.state, h.need = "idle", False
            self.note("unfenced", site=h.site, after_ms=int((now() - h.hide_at) * 1000))
        return web.json_response({"ok": True, "state": h.state})

    async def h_giveback(self, req):
        b = await self.body(req)
        h = self.hold(b["user_id"], b["site"])
        if h.state == "cloud":
            asyncio.create_task(self.give_back(h, b.get("reason") or "person", b.get("device")))
            return web.json_response({"ok": True, "state": "returning"}, status=202)
        return web.json_response({"ok": True, "state": h.state})

    async def h_stop(self, req):
        b = await self.body(req)
        user, key = b["user_id"], f"{b['bot']}/{b.get('task') or ''}"
        for (u, site), h in list(self.holds.items()):
            if u == user and key in h.pages:
                p = h.pages[key]
                try:
                    await p["es"].interrupt("the person stopped the task") if hasattr(p["es"], "interrupt") else None
                except Exception:
                    pass
                await self.checkpoint(h, key)
                await self.close_page(h, key)
                h.tasks = [t for t in h.tasks if f"{t['bot']}/{t['task']}" != key]
                if not h.pages and h.state == "cloud":
                    asyncio.create_task(self.give_back(h, "task_end"))
                return web.json_response({"ok": True, "stopped": key})
        return web.json_response({"ok": True, "stopped": None})

    async def h_command(self, req):
        b = await self.body(req)
        user, site, cmd = b["user_id"], b["site"], b["command"]
        h = self.hold(user, site)
        asyncio.create_task(self.run_command(h, cmd, int(b.get("epoch") or h.epoch)))
        return web.json_response({"ok": True}, status=202)

    async def h_cancel(self, req):
        b = await self.body(req)
        cid = req.match_info["id"]
        for h in self.holds.values():
            for key, p in h.pages.items():
                if p.get("running") == cid and hasattr(p["es"], "interrupt"):
                    await p["es"].interrupt("the bot cancelled the command")
                    return web.json_response({"ok": True, "outcome": "cancel_requested_running"})
        return web.json_response({"ok": True, "outcome": "not_running"})

    async def h_status(self, req):
        self.auth.check_secret(req)
        user = req.query.get("user_id")
        pages = []
        for (u, site), h in self.holds.items():
            if user and u != user:
                continue
            for key in h.pages:
                bot, task = key.split("/", 1)
                try:
                    url = (await h.pages[key]["es"].url()).get("url")
                except Exception:
                    url = None
                pages.append({"site": site, "bot": bot, "task": task, "url": url, "tier": self.tier, "state": h.state})
        return web.json_response({"pages": pages, "holds": [h.summary() for (u, _), h in self.holds.items() if not user or u == user],
                                  "events": self.events[-int(req.query.get("n", 50)):]})

    # ---- running a bot command

    async def run_command(self, h, cmd, epoch):
        cid = cmd.get("id")
        task = cmd.get("task") or ""
        key = f"{cmd.get('bot_user_id')}/{task}"
        st, r = await self.plugin.ack(cid, self.device_name, epoch)
        if st != 200:
            self.note("ack_refused", id=cid[:8], status=st, error=(r or {}).get("error"))
            return
        if key not in h.pages and h.state == "cloud":
            # a task of this site the cloud did not open yet (a new task, or one the phone had not synced)
            try:
                es = await self.engine.open(None, {"width": 402, "height": 874}, lambda ev: None, site=h.site)
                sh = self.shadows.get((h.user, h.site))
                bundle = sh.bundle() if sh else (self.store.get("jar", h.user, h.site) or {"cookies": [], "origins": {}})
                await es.set_cookies([c for c in bundle.get("cookies", []) if H.in_site(c, h.site)])
                h.pages[key] = {"es": es, "lock": asyncio.Lock(), "partitions": {}, "fp": None}
            except Exception as e:
                await self.plugin.result(cid, {"ok": False, "error": "unavailable", "outcome": f"the cloud page could not open: {type(e).__name__}"})
                return
        p = h.pages.get(key)
        if not p:
            await self.plugin.result(cid, {"ok": False, "error": "no_browser", "outcome": "the cloud holds no page of this task"})
            return
        async with p["lock"]:
            p["running"] = cid
            h.last_command = now()
            t0 = now()
            ev = (h.eval or {}).get(key) or {}
            if cmd.get("action") in ("page_text", "app_open", "widget_snapshot", "app_snapshot", "hub_snapshot"):
                res = {"ok": False, "error": "unsupported", "outcome": f"{cmd.get('action')} runs on the person's phone, not in the cloud"}
            elif hasattr(p["es"], "exec_command"):
                try:
                    res = await p["es"].exec_command(cmd, ev, timeout=max(5, (cmd.get("deadline", 0) / 1000 - now())))
                except Exception as e:
                    res = {"ok": False, "error": "action_failed", "outcome": f"the cloud executor failed: {type(e).__name__}"}
            else:
                res = {"ok": False, "error": "unsupported", "outcome": "this cloud tier does not run bot commands yet"}
            if res.get("error") == "denied" and cmd.get("action") == "eval":
                res["error"] = "needs_person"
                res["outcome"] = "running this code needs the person's answer, and their phone is away: ask the person, or hand the page over"
            res["runs_on"], res["cloud_tier"] = "cloud", self.tier
            p["running"] = None
            h.last_command = now()
        st, _ = await self.plugin.result(cid, res)
        self.note("command", site=h.site, action=cmd.get("action"), ok=res.get("ok"), error=res.get("error"),
                  ms=int((now() - t0) * 1000), delivered=st)
        await self.checkpoint(h, key)
        if res.get("handover_id"):
            # the bot needs the person: the page goes back to the phone, where the request card shows on open
            asyncio.create_task(self.give_back(h, "handover"))
        elif cmd.get("action") == "close":
            await self.close_page(h, key)
            if not h.pages:
                asyncio.create_task(self.give_back(h, "task_end"))

    # ---- device → service

    async def h_ws(self, req):
        user, device = self.auth.ticket(req)
        d = self.devices.setdefault((user, device), Device(user, device))
        ws = web.WebSocketResponse(heartbeat=None, max_msg_size=24 << 20)
        await ws.prepare(req)
        if d.ws is not None and not d.ws.closed:
            await d.ws.close()
        d.ws, d.closed_at, d.last_hb, d.state = ws, None, now(), "active"
        try:
            async for m in ws:
                if m.type != WSMsgType.TEXT:
                    continue
                try:
                    msg = json.loads(m.data)
                except Exception:
                    continue
                d.last_hb = now()
                t = msg.get("t")
                if t == "hb":
                    d.state = msg.get("state") or "active"
                    continue
                if t != "sync":
                    continue
                site, page = msg.get("site") or "", msg.get("page") or ""
                if not site or not page:
                    continue
                sh = self.shadow(user, site)
                pg = sh.pages.get(page) or {}
                if not msg.get("full") and msg.get("base") != pg.get("seq"):
                    await ws.send_str(json.dumps({"t": "need_full", "site": site, "page": page}))
                    continue
                sh.merge(page, msg.get("d") or {}, bool(msg.get("full")), len(m.data))
                sh.pages[page]["seq"] = msg.get("seq")
                over = {o: v for o, v in sh.over_budget.items()}
                if over:
                    await ws.send_str(json.dumps({"t": "over_budget", "site": site, "page": page, "detail": "; ".join(over.values())}))
                await ws.send_str(json.dumps({"t": "synced", "site": site, "page": page, "seq": msg.get("seq")}))
        finally:
            if d.ws is ws:
                d.ws, d.closed_at = None, now()
        return ws

    async def h_mailbox(self, req):
        user, device = self.auth.ticket(req)
        site = req.match_info["site"]
        if req.method == "GET":
            m = self.store.get("mail", user, site)
            if m is None:
                raise web.HTTPNotFound()
            return web.json_response(m)
        self.store.drop_indexed("mail", user, site)
        return web.json_response({"ok": True})

    async def h_frame(self, req):
        user, device = self.auth.ticket(req)
        h = self.holds.get((user, req.match_info["site"]))
        task = req.match_info["task"]
        key = f"{req.match_info['bot']}/{'' if task == '_' else task}"      # "_" is the bot's default task (task "")
        if not h or key not in h.pages:
            raise web.HTTPNotFound()
        jpg = await h.pages[key]["es"].snapshot("css", 60)
        return web.Response(body=jpg, content_type="image/jpeg")

    async def h_health(self, req):
        return web.json_response({"ok": True, "tier": self.tier, "engine": self.args.engine, "pages": self.live_pages(),
                                  "holds": len(self.holds)})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tier", choices=["standard", "reliable"], required=True)
    ap.add_argument("--engine", choices=["macwk", "webkit", "chromium"], required=True)
    ap.add_argument("--port", type=int, default=8975)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--plugin-url", default=os.environ.get("RELAY_CLOUD_PLUGIN_URL", "http://127.0.0.1:8065"))
    ap.add_argument("--secret-file", default=os.environ.get("RELAY_CLOUD_SECRET_FILE"))
    ap.add_argument("--state-dir", default=os.environ.get("RELAY_CLOUD_STATE", str(Path.home() / "relay-builds/cloudhandoff-cloud/state")))
    args = ap.parse_args()
    cloud = Cloud(args)
    app = web.Application(client_max_size=32 << 20)
    app.on_startup.append(cloud.start)
    app.on_cleanup.append(cloud.stop)
    r = app.router
    r.add_get("/health", cloud.h_health)
    r.add_post("/v1/committed", cloud.h_committed)
    r.add_post("/v1/need", cloud.h_need)
    r.add_post("/v1/unfenced", cloud.h_unfenced)
    r.add_post("/v1/giveback", cloud.h_giveback)
    r.add_post("/v1/stop", cloud.h_stop)
    r.add_post("/v1/commands", cloud.h_command)
    r.add_post("/v1/commands/{id}/cancel", cloud.h_cancel)
    r.add_get("/v1/status", cloud.h_status)
    r.add_get("/v1/devices/ws", cloud.h_ws)
    r.add_get("/v1/mailbox/{site}", cloud.h_mailbox)
    r.add_post("/v1/mailbox/{site}/ack", cloud.h_mailbox)
    r.add_get("/v1/frames/{site}/{bot}/{task}", cloud.h_frame)
    web.run_app(app, host=args.host, port=args.port, print=None, access_log=None)


if __name__ == "__main__":
    main()
