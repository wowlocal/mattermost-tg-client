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
import copy
import re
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
EXPORT_LIMIT_S = 15.0         # reading a page before it closes: a stuck page never answers, its checkpoint stands in
CLOUD_FIRST_IDLE_S = 900.0    # cloud-first (docs/relay-cloud-first.md): a site idle this long closes in the cloud and its
                              # state goes back without its pages (idle_end); idle in the cloud costs the phone nothing
HB_TIMEOUT_S = 3.0            # the phone's heartbeat on the device socket
STEP_WAIT_S = 20.0            # a give-back waits this long for the running step
TAKEOVER_LIMIT_S = 18.0       # a takeover (opening, import, settle, the signed-in check) ends within this; the
                              # plugin sends a route still moving after 30 s back to the phone
BUDGET_PER_MIN = 256 << 10    # sync bytes per origin per minute
BUDGET_TOTAL = 2 << 20        # shadow bytes per origin
# Interactive returns use chunk acknowledgements, independently of warm
# sync. Bound outstanding working memory, including abandoned transfers.
RETURN_CHUNK = 512 << 10
RETURN_PAGE_LIMIT = 32 << 20  # matches the service's complete request envelope
RETURN_BATCH_LIMIT = 40 << 20  # within the device proxy response envelope (48 MiB)
RETURN_POOL_LIMIT = 128 << 20  # reservations across devices and unclaimed receipts
RETURN_IDLE = 25.0
CAP_PER_PERSON = 6
CAP_PER_SERVICE = 24
SHADOWS_PER_PERSON = 32       # sites a person's phone may keep shadows of; the least recently synced goes first
ROUTE_TRIES = 6               # a route call is tried again while the plugin cannot be reached (1 s, doubling)


def transfer_tag(token):
    """Correlate a receipt with the optional device log without logging the receipt."""
    if not isinstance(token, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{8,64}", token):
        return None
    return hashlib.sha256(("relay.handoff.v1|" + token).encode()).hexdigest()[:16]


def return_reason(detail):
    # The detail may include a URL, a response, or a string supplied by the
    # page. The emitted vocabulary must remain independent of those values.
    if not isinstance(detail, str):
        return "unknown"
    if detail in ("navigation not confirmed", "no page"):
        return "navigation"
    if detail == "page changed during transfer":
        return "page_changed"
    if detail in ("no recent snapshot from the returning device", "the returned page has no current device snapshot"):
        return "missing_snapshot"
    if detail == "required page state was not fully imported":
        return "incomplete"
    if detail == H.MISSING_SIGN_OUT:
        return "missing_sign_out"
    if (detail.startswith("the cloud landed on a sign-in path") or
            detail in ("the cloud landed on a page with a password field",
                       "the cloud page says it is signed out; the phone's did not")):
        return "sign_in"
    if detail in (H.AUTH_SCREEN, H.APP_NOT_READY):
        return "sign_in" if detail == H.AUTH_SCREEN else "app_not_ready"
    if detail.startswith("the cloud page's own API calls got ") or detail.startswith("the cloud page's latest API call"):
        return "api_auth_error"
    if detail.startswith("the site served the cloud a challenge"):
        return "site_block"
    if detail in ("invalid upload size", "origin exceeds 2 MiB", "return page too large", "return batch too large"):
        return "size"
    if detail in ("return capacity", "sync rate limit"):
        return "capacity"
    if detail in ("upload out of order", "duplicate upload", "return mismatch"):
        return "sequence"
    if detail in ("page changed", "incomplete return", "invalid origin", "invalid return"):
        return "incomplete"
    if detail in ("invalid upload part", "invalid upload length"):
        return "invalid_part"
    return "unknown"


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
        data = n + self.aead.encrypt(n, compact_bytes(obj), f"{kind}|{user}|{site}".encode())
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

    async def release(self, cid, device, epoch):
        """A command this tier will not run (its site is going back): the plugin holds it and re-targets it."""
        return await self.call("POST", f"/v2/cloud/svc/commands/{cid}/release", {"device": device, "epoch": epoch})

    async def presence(self, user):
        st, r = await self.call("GET", f"/v2/cloud/svc/presence?user_id={user}")
        return r if st == 200 else {"online": True}      # unknown: assume online (never take over on a guess)


# ------------------------------------------------------------------------------------------------ shadows and holds

def compact_bytes(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


def compact_size(value):
    return len(compact_bytes(value))


def mailbox_bytes(bundle):
    # The origin and each page carry some of the same fields. A large
    # non-ASCII database must not grow sixfold or duplicate a large draft.
    origins = bundle.get("origins") or {}
    pages = bundle.get("pages") or []
    clean = {}
    for origin, state in origins.items():
        if not isinstance(state, dict):
            clean[origin] = state
            continue
        copy = dict(state)
        for page in pages:
            if E.origin_of(page.get("url") or "") != origin:
                continue
            for field in ("pageState", "sessionStorage"):
                if field in page and copy.get(field) == page[field]:
                    copy.pop(field, None)
        clean[origin] = copy
    return compact_bytes({**bundle, "origins": clean})


class ReturnUpload:
    """Only this connection may append contiguous bytes to an attempt."""
    def __init__(self, socket, seq, token, total, t):
        self.socket, self.seq, self.token, self.total = socket, seq, token, total
        self.expires = t + RETURN_IDLE
        self.data = bytearray()


class ReturnBatch:
    """One bounded, short-lived, device-bound return attempt per person and site."""
    def __init__(self, device, token, t):
        self.device, self.token, self.expires = device, token, t + 60
        self.deadline = t + 150  # 120s client upload plus a bounded commit window
        self.data = {}
        self.sizes = {}

    def touch(self, t):
        self.expires = min(self.deadline, t + 60)

    def add(self, key, data):
        if key in self.data:
            return self.data[key] == data
        size = compact_size(data)
        if len(self.data) >= CAP_PER_PERSON or size + sum(self.sizes.values()) > RETURN_BATCH_LIMIT:
            return False
        self.sizes[key] = size
        self.data[key] = data
        return True


class Shadow:
    """The phone's state of one site, kept current by deltas (per page: url, page state, signature)."""

    def __init__(self, user, site):
        self.user, self.site = user, site
        self.cookies = {}          # wire key -> cookie
        self.origins = {}          # origin -> {localStorage, sessionStorage, indexedDB, cacheStorage}
        self.tab_storage = {}      # (task key, origin) -> sessionStorage
        # A nonempty binding is (bot, device, cookies at capture).
        # None invalidates this origin even if a previous jar exists.
        self.phone_writers = {}
        self.pages = {}            # "bot/task" -> {url, pageState, phoneSignature, viewport, seq}
        self.hosts = set()
        self.play_hosts = set()     # hosts in play outside the site (an identity provider): their cookies are carried
        self.last_writer = None
        self.last_sync = 0.0
        self.display = None       # (expires, settings, last measured mobile viewport)
        self.bytes_window = {}     # origin -> [(t, bytes)]
        self.over_budget = {}      # origin -> detail (only while the origin is over a budget)

    def candidate(self, key, origins):
        updated = copy.copy(self)
        updated.cookies = self.cookies.copy()
        updated.hosts = self.hosts.copy()
        updated.play_hosts = self.play_hosts.copy()
        updated.tab_storage = self.tab_storage.copy()
        updated.phone_writers = self.phone_writers.copy()
        updated.pages = self.pages.copy()
        updated.pages[key] = dict(self.pages.get(key, {}))
        updated.origins = self.origins.copy()
        for o in origins:
            if o in self.origins:
                current = self.origins[o]
                updated.origins[o] = {**current, "localStorage": current["localStorage"].copy(),
                                      "sessionStorage": current["sessionStorage"].copy()}
        updated.bytes_window = self.bytes_window.copy()
        updated.over_budget = {}
        return updated

    def merge(self, page, d, full, nbytes, lane='warm'):
        if full:
            # a full sync carries every cookie of the page's hosts: the site's cookies are one jar on the phone
            self.cookies = {}
        for h in d.get("hosts") or []:
            h = (h or "").lower()
            if h and not H.host_in_site(h, self.site) and len(self.play_hosts) < H.PLAY_HOSTS_LIMIT:
                self.play_hosts.add(h)
        for c in d.get("cookies_up") or []:
            c = dict(c)
            k = c.pop("key", None) or H.cookie_wire_key(c)
            if not self.site or H.cookie_in_play(c, self.site, self.play_hosts):
                self.cookies[k] = c
        for k in d.get("cookies_del") or []:
            self.cookies.pop(k, None)
        for o, od in (d.get("origins") or {}).items():
            if not H.origin_in_site(o, self.site):
                continue                                   # the import filter starts here
            cur = self.origins.setdefault(o, {"localStorage": {}, "sessionStorage": {}, "indexedDB": [], "cacheStorage": []})
            cur["sessionStorage"] = self.tab_storage.get((page, o), {}).copy()
            for area, sk, dk in (("localStorage", "ls_set", "ls_del"), ("sessionStorage", "ss_set", "ss_del")):
                if od.get(area + "_full") is not None:
                    cur[area] = dict(od[area + "_full"])
                cur[area].update(od.get(sk) or {})
                for k in od.get(dk) or []:
                    cur[area].pop(k, None)
            self.tab_storage[page, o] = cur["sessionStorage"]
            for big in ("indexedDB", "cacheStorage", "idbSkipped", "cacheSkipped", "nonExtractableKeys"):
                if big in od:
                    cur[big] = od[big]
            # Separate the bounded full copy and explicit returns from the
            # ongoing background delta allowance. Waiting cannot make a single
            # 280 KiB database fit into a 256 KiB window.
            if lane == "return":
                # A complete, fenced return is bounded by the staging pool,
                # not the shadow budget or the previous minute of edits.
                self.over_budget.pop(o, None)
                continue
            limit = {"warm": BUDGET_PER_MIN, "initial": BUDGET_TOTAL}[lane]
            bucket = (o, lane)
            win = [(t, b) for t, b in self.bytes_window.get(bucket, []) if now() - t < 60]
            if nbytes:
                win.append((now(), nbytes))
            self.bytes_window[bucket] = win
            if compact_size(cur) > BUDGET_TOTAL:
                self.over_budget[o] = "origin exceeds 2 MiB"
            elif sum(b for _, b in win) > limit:
                self.over_budget[o] = "sync rate limit"
            else:
                self.over_budget.pop(o, None)
        pg = self.pages.setdefault(page, {})
        for k in ("url", "pageState", "phoneSignature", "phoneProbe", "viewport", "observed", "deviceProfile"):
            if k in d:
                pg[k] = d[k]
        for h in d.get("hosts") or []:
            if H.host_in_site(h, self.site):
                self.hosts.add(h)
        self.last_sync = now()

    def remember_display(self, profile, viewport=None, expires=None):
        if not profile:
            return
        prior, measured = self.recent_display()
        if prior != profile:
            measured = None
        screen = profile.get("screen")
        if screen and isinstance(viewport, dict):
            css = E.device_viewport(viewport)
            # A desktop-layout page, keyboard or rotation must not resize every subsequent mobile tab.
            if (viewport == css and abs(css["width"] - screen["width"]) <= 1
                    and screen["height"] * 0.6 <= css["height"] <= screen["height"]):
                measured = css
        limit = now() + CLOUD_FIRST_IDLE_S
        self.display = (min(limit, expires) if expires is not None else limit, profile, measured)

    def recent_display(self):
        if self.display and now() < self.display[0]:
            return self.display[1:]
        self.display = None
        return None, None

    def bundle(self):
        return {"cookies": list(self.cookies.values()), "origins": self.origins, "hosts": sorted(self.hosts),
                "play_hosts": sorted(self.play_hosts)}

    def for_page(self, key, bundle):
        # Even two tabs of the same origin have distinct sessionStorage.
        # Unknown pages must never inherit the last sibling's tab storage.
        per_page = {o: {**v, "sessionStorage": self.tab_storage.get((key, o), {})}
                    for o, v in (bundle.get("origins") or {}).items() if isinstance(v, dict)}
        return {**bundle, "origins": per_page}

    def seed(self, final):
        """The phone's state as it will be after it takes a give-back's final state back (the cloud's cookies and
        storage win for what the cloud holds): a cloud start before the phone syncs again starts from the cloud's latest
        state (a refresh token it rotated), never from what the phone had before the commit. No page has a base: each
        page's next delta is asked for a full sync."""
        self.cookies = {H.cookie_wire_key(c): dict(c) for c in final.get("cookies") or [] if H.in_site(c, self.site)}
        self.origins = {}
        for o, od in (final.get("origins") or {}).items():
            if not od or od.get("error") or not H.origin_in_site(o, self.site):
                continue
            self.origins[o] = {"localStorage": dict(od.get("localStorage") or {}), "sessionStorage": dict(od.get("sessionStorage") or {}),
                               "indexedDB": od.get("indexedDB") or [], "cacheStorage": od.get("cacheStorage") or []}
            for big in ("idbSkipped", "cacheSkipped", "nonExtractableKeys"):
                if big in od:
                    self.origins[o][big] = od[big]
        self.pages = {}
        self.tab_storage = {}
        self.phone_writers = {}
        for page in final.get("pages") or []:
            if page.get("ended") or not H.page_url_in_site(page.get("url") or "", self.site):
                continue
            origin = E.origin_of(page["url"])
            own = page.get("sessionStorage")
            if own is None and len(final["pages"]) == 1:
                own = (self.origins.get(origin) or {}).get("sessionStorage")
            if isinstance(own, dict):
                self.tab_storage[f'{page.get("bot")}/{page.get("task")}', origin] = own
        self.hosts = {h for h in final.get("hosts") or [] if H.host_in_site(h, self.site)}
        self.bytes_window, self.over_budget = {}, {}
        self.last_sync = now()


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
        self.pages = {}            # "bot/task" -> {es, lock, partitions, fp, last, running}
        self.last_command = 0.0
        self.busy = asyncio.Lock()
        self.reason = ""
        self.jar = None            # the person's last state of this site (the cloud jar)
        self.imported = set()      # wire keys of the cookies put into the cloud's pages (deletions are told back)
        self.preparing = {}        # includes ack, context creation and shared storage import
        self.stopped_before_open = set()
        self.queued = {}           # command id -> page key: acked, waiting for the page's lock
        self.cancelled = set()     # command ids the bot cancelled before they ran
        self.pending_giveback = None   # (reason, device): a Bring back asked while committed or moving
        self.pending_stops = set()     # page keys stopped while moving
        self.opening = []              # engine sessions a running takeover opened (closed if it is cut short)
        self.takeover_slots = 0        # one takeover at a time under busy, before its pages are published
        self.transient_slots = 0       # extra tabs opening or pages still exporting/closing outside pages
        self.passkey = {}              # page key -> origin: the page asked for a passkey (WebAuthn), which is on the phone
        self.play_hosts = set()        # hosts in play outside the site, from the bundle the takeover imported
        # Browser contexts are independent. Reads and closes of a stale
        # sibling must not become writes to the persistent login.
        self.origin_versions = {}      # (bot, origin) -> latest observed persistent revision
        self.lost = {}                 # page -> its last state: it froze and was closed, and is not open again yet
        self.closed = {}               # page key -> {"state": export_state(...), "last"}: a task's page that ended in the
                                       # cloud (the bot's close, a Stop), for the give-back's mailbox
        # cloud-first (docs/relay-cloud-first.md)
        self.require_cloud = False
        self.return_snapshot = None
        self.review_task = None
        self.cloud_first = False       # committed by the plugin's cloud-first start, return or away commit
        self.fresh = set()             # page keys opened for the first time: about:blank + cookies, the command navigates
        self.seed_until = 0.0          # a present device's cookies are awaited until then (a start)
        self.seeded = False            # its seed arrived (the first one per epoch counts)
        self.storage_changed = False
        self.seed_device = None
        self.presentation = None       # validated phone display settings, only for this hold

    def summary(self):
        return {"site": self.site, "state": self.state, "epoch": self.epoch, "pages": sorted(self.pages),
                "since_hide_s": round(now() - self.hide_at, 1) if self.hide_at else None,
                "need": self.need, "idle_s": round(now() - self.last_command, 1) if self.last_command else None,
                "queued": len(self.queued), "pending_giveback": bool(self.pending_giveback), "cloud_first": self.cloud_first,
                "seeded": self.seeded}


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
        secret = Path(args.secret_file).read_text().strip() if args.secret_file else os.environ.get("RELAY_CLOUD_SECRET", "").strip()
        if not secret:
            raise SystemExit("no service secret (--secret-file or RELAY_CLOUD_SECRET)")
        self.tier = args.tier
        self.device_name = f"cloud:{args.tier}"
        self.auth = Auth(secret)
        self.store = Store(args.state_dir, secret)
        self.plugin = Plugin(args.plugin_url, secret)
        self.returns = {}          # (user, site) -> ReturnBatch
        self.uploads = {}          # (user, device, site, page) -> ReturnUpload
        self.shadows = {}          # (user, site) -> Shadow
        self.early_seeds = {}      # (user, site) -> (epoch, body, t): a seed that came before its commit
        self.holds = {}            # (user, site) -> Hold
        self.devices = {}          # (user, device) -> Device
        self.engine = None
        self.events = []
        self.closing = set()       # frozen pages being closed

    # ---- lifecycle

    async def start(self, app):
        await self.plugin.start()
        if self.args.engine == "macwk":
            self.engine = await E.MacWKEngine().start()
        else:
            from playwright.async_api import async_playwright
            self.pw = await async_playwright().start()
            self.engine = await E.PlaywrightEngine(self.pw, self.args.engine).start()
        self.engine.on_exit = self.engine_lost
        log(f"relay-cloud {self.tier} ({self.args.engine}) on :{self.args.port}; engine up in {self.engine.start_ms} ms")
        app["watch"] = asyncio.create_task(self.watchdog())
        app["recovery"] = asyncio.create_task(self.give_back_checkpoints())

    async def stop(self, app):
        jobs = [app[k] for k in ("watch", "recovery") if app.get(k) is not None]
        for job in jobs:
            job.cancel()
        await asyncio.gather(*jobs, return_exceptions=True)
        try:
            for h in list(self.holds.values()):
                for key in list(h.pages):
                    try:
                        await asyncio.wait_for(self.checkpoint(h, key), 5)
                    except asyncio.TimeoutError:
                        self.note("checkpoint_error", user=h.user, site=h.site, error="TimeoutError", epoch=h.epoch)
                    await self.close_page(h, key)
        finally:
            if getattr(self.plugin, "http", None) is not None:
                await self.plugin.http.close()
            if getattr(self, "pw", None) is not None:
                await self.engine.egress.close()
                await self.pw.stop()

    def note(self, kind, user=None, **kw):
        """An event for /v1/status (the person's id with it, so two people's runs can be told apart; the route is
        secret-gated) and the log (a short hash of the person instead of the id)."""
        ev = {"t": round(now(), 3), "kind": kind, **kw}
        if user:
            ev["user"] = user
        self.events.append(ev)
        del self.events[:-2000]
        who = {"u": hashlib.sha256(user.encode()).hexdigest()[:8]} if user else {}
        log(f"{kind} {json.dumps({**who, **{k: v for k, v in kw.items() if k not in ('detail',)}}, default=str)[:260]}")

    def transfer_note(self, user, token, phase, code, *, total=None, received=None):
        tag = transfer_tag(token)
        if not tag:
            return
        sizes = {k: v for k, v in (("bytes", total), ("received", received))
                 if type(v) is int and 0 <= v <= (1 << 31)}
        self.note("transfer", user=user, attempt=tag, phase=phase, code=code, **sizes)

    def hold(self, user, site):
        k = (user, site)
        if k not in self.holds:
            self.holds[k] = Hold(user, site)
        return self.holds[k]

    def shadow(self, user, site):
        k = (user, site)
        if k not in self.shadows:
            mine = [(sh.last_sync, key) for key, sh in self.shadows.items() if key[0] == user]
            if len(mine) >= SHADOWS_PER_PERSON:
                # the person's least recently synced shadow goes (a later delta asks for a full sync)
                self.shadows.pop(min(mine)[1], None)
            self.shadows[k] = Shadow(user, site)
        return self.shadows[k]

    def live_pages(self, user=None):
        return sum(len(h.pages) for (u, _), h in self.holds.items() if user is None or u == user)

    def occupied(self, user=None):
        return sum(len(h.pages) + h.takeover_slots + h.transient_slots
                   for h in self.holds.values() if user is None or h.user == user)

    def over_cap(self, user, more):
        return self.occupied() + more > CAP_PER_SERVICE or self.occupied(user) + more > CAP_PER_PERSON

    async def route_until_answered(self, user, site, from_epoch, to, device, reason, failed=None):
        """A route call tried again while the plugin cannot be reached or fails (5xx): 1 s, doubling, ROUTE_TRIES in
        all. A 409 (the epoch moved) or another 4xx is an answer."""
        st, r = 0, {}
        for i in range(ROUTE_TRIES):
            if i:
                await asyncio.sleep(min(30.0, 2.0 ** (i - 1)))
            st, r = await self.plugin.route(user, site, from_epoch, to, device, self.tier, reason, failed=failed)
            if st and st < 500:
                break
        return st, (r if isinstance(r, dict) else {})

    @staticmethod
    def back_on_phone(st, r):
        """The route is the phone's after a route → phone call: it took (200), or it had moved there already (409)."""
        return st == 200 or (st == 409 and (r.get("route") or {}).get("state") == "phone")

    # ---- the watchdog: by-need takeover, idle give-back

    async def watchdog(self):
        while True:
            await asyncio.sleep(0.25)
            t = now()
            self.prune_returns(t)
            for h in list(self.holds.values()):
                if h.busy.locked():
                    continue
                if h.state == "committed":
                    since = t - h.hide_at
                    if h.seed_until and t < h.seed_until and not h.seeded:
                        continue                               # a start waits a moment for the phone's sign-ins
                    if since >= MIN_SINCE_HIDE_S and (h.need or since >= NO_NEED_TAKEOVER_S):
                        asyncio.create_task(self.takeover(h, "need" if h.need else "no command in 60 s"))
                elif h.state == "cloud" and h.last_command and not h.queued:
                    if h.cloud_first and t - h.last_command >= CLOUD_FIRST_IDLE_S:
                        asyncio.create_task(self.give_back(h, "idle_end"))
                    elif not h.cloud_first and t - h.last_command >= IDLE_GIVEBACK_S:
                        asyncio.create_task(self.give_back(h, "idle"))
            for d in self.devices.values():
                if d.ws is not None and d.last_hb and t - d.last_hb > HB_TIMEOUT_S:
                    d.state = "stale"

    # ---- takeover

    async def takeover(self, h, reason):
        async with h.busy:
            if h.state != "committed":
                return
            try:
                ok = await asyncio.wait_for(self._takeover(h, reason), TAKEOVER_LIMIT_S)
            except (Exception, asyncio.TimeoutError) as e:
                # never left moving: whatever opened is closed and the site goes back (transient)
                ok = False
                self.note("takeover_error", user=h.user, site=h.site, error=type(e).__name__)
                for es in h.opening:
                    await self.safe_close(es)
                for key in list(h.pages):
                    await self.close_page(h, key)
                if h.state in ("moving", "cloud"):
                    await self.route_until_answered(h.user, h.site, h.epoch, "phone", h.device, "unavailable", failed="unavailable")
                h.state = "idle"
            finally:
                h.takeover_slots = 0
            h.opening = []
            if not ok:
                h.pending_giveback, h.pending_stops = None, set()
                h.presentation = None
        if ok:
            await self.after_takeover(h)

    async def _takeover(self, h, reason):
        # Reserve the whole site before the first await. Concurrent commits, even for one person, have
        # distinct locks. A second delivery of the commit must not grow the batch after admission.
        tasks = tuple(h.tasks)
        if self.over_cap(h.user, len(tasks)):
            await self.route_until_answered(h.user, h.site, h.epoch, "phone", h.device, "cloud_full", failed="cloud_full")
            h.state = "idle"
            self.note("takeover_refused", user=h.user, site=h.site, why="cloud_full")
            return False
        h.takeover_slots = len(tasks)
        commit_epoch = h.epoch
        t0 = now()
        st, r = await self.plugin.route(h.user, h.site, h.epoch, "moving", self.device_name, self.tier, reason)
        if st != 200:
            self.note("takeover_lost", user=h.user, site=h.site, status=st)
            h.state = "idle"
            return False
        h.epoch = (r.get("route") or {}).get("epoch", h.epoch + 1)
        h.state = "moving"
        sh = self.shadows.get((h.user, h.site))
        if h.require_cloud and h.return_snapshot:
            sh = self.returned_shadow(h, tasks)
        jar = h.jar or self.store.get("jar", h.user, h.site) or {}
        bundle = sh.bundle() if sh and (sh.cookies or sh.origins or h.seeded or sh.last_writer) else jar
        # A late/absent seed may reuse recent display settings for this person and site only.
        recent, measured = sh.recent_display() if sh and h.cloud_first else (None, None)
        if not h.presentation:
            h.presentation = recent
        failed, why = None, None
        opened = []
        es = None
        for task in tasks:
            key = f"{task['bot']}/{task['task']}"
            if key in h.pending_stops:
                continue
            pg = (sh.pages.get(key) if sh else None) or {}
            # only an http(s) address of the hold's site: the synced URL is the device's word (a file: URL or another
            # host would be read back through frames and the mailbox)
            url = next((u for u in (pg.get("url"), task.get("url")) if H.page_url_in_site(u, h.site)), None)
            if h.require_cloud and h.return_snapshot and (
                    pg.get("url") != task.get("url") or
                    (pg.get("pageState") or {}).get("url", url) != url):
                failed, why = "unavailable", "page changed during transfer"
                break
            if h.require_cloud and not h.return_snapshot and (
                    pg.get("source_device") != h.device or now() - pg.get("synced_at", 0) > 30 or
                    not sh or sh.last_writer != h.device):
                failed, why = "unavailable", "no recent snapshot from the returning device"
                break
            if h.require_cloud and (not url or not isinstance(pg.get("phoneSignature"), dict)
                                    or not pg["phoneSignature"] or key in h.fresh):
                # The user just acted. Neither an old jar nor a blank new tab is a valid
                # substitute for the device's acknowledged page.
                failed, why = "unavailable", "the returned page has no current device snapshot"
                break
            if not url and key not in h.fresh:
                continue
            es = None
            if key in h.fresh:
                # Seed only persistent origin data into a private helper. The held open
                # is the only navigation to the real address, which may be single-use.
                try:
                    viewport = measured or E.device_viewport((h.presentation or {}).get("screen"))
                    es = await self.engine.open(None, viewport, self.page_events(h, key), site=h.site, profile=h.presentation)
                    h.opening.append(es)
                    t_ck = now()
                    cookies = [c for c in bundle.get("cookies", []) if H.unexpired(c) and
                               H.cookie_in_play(c, h.site, bundle.get("play_hosts") or ())]
                    cookies_result = await es.set_cookies(cookies)
                    if not isinstance(cookies_result, dict) or cookies_result.get("failed"):
                        raise RuntimeError("session cookies not accepted")
                    await self.prime_fresh(es, h, task, jar, cookies)
                except Exception as e:
                    failed, why = "unavailable", f"{type(e).__name__}: {str(e)[:120]}"
                    break
                opened.append((key, es, {"partitions": {H.cookie_key(c): c["partition"] for c in cookies if c.get("partition")},
                                         "cookie_failed": (cookies_result or {}).get("failed", []),
                                "timings": {"cookies_ms": int((now() - t_ck) * 1000), "fresh": True}}))
                es = None
                continue
            try:
                mobile = E.start_profile(pg.get("deviceProfile"))
                if mobile and sh:
                    h.presentation = mobile
                    sh.remember_display(mobile, pg.get("viewport"))
                profile = mobile or h.presentation
                viewport = pg.get("viewport") or measured or E.device_viewport((profile or {}).get("screen"))
                es = await self.engine.open(None, viewport, self.page_events(h, key), site=h.site, profile=profile)
                h.opening.append(es)
                page_state = pg.get("pageState")
                if h.cloud_first and not pg:
                    page_state = self.restart_page(jar, bundle, commit_epoch, key, url, h.site)
                page_bundle = sh.for_page(key, bundle) if sh is not None and sh.origins else bundle
                imp = await H.import_state(es, page_bundle, url, page_state, site=h.site, play_hosts=bundle.get("play_hosts") or ())
                nav = imp.get("nav") or {}
                if not imp.get("blocked") and isinstance(nav, dict) and str(nav.get("status")).startswith("error"):
                    failed, why = "unavailable", "navigation not confirmed"
                    break
                if h.require_cloud and imp.get("incomplete"):
                    failed, why = "unavailable", "required page state was not fully imported"
                    break
                if imp.get("blocked"):
                    # the site's address is not one a cloud page may load: it will not continue here
                    failed, why = "refused", imp["blocked"]
                    break
                # Only a fresh, complete, explicitly handed-back page can
                # enter review. No warm shadow, neighbouring task, arbitrary
                # new navigation or automatic recovery gets this exception.
                if (h.cloud_first and h.require_cloud and h.return_snapshot and
                        h.review_task == key and not imp.get("incomplete")):
                    chk = await H.check(es, pg.get("phoneSignature"), review_origin=E.origin_of(url))
                else:
                    chk = await H.check(es, pg.get("phoneSignature"))
            except Exception as e:
                # an engine error or crash is transient: the next hide may try again (never the 24-hour memory)
                failed, why = "unavailable", f"{type(e).__name__}: {str(e)[:120]}"
                break
            opened.append((key, es, imp))
            es = None
            if chk.get("review") is not None:
                imp["review"] = chk["review"]
                continue
            if not chk.get("signedIn") and (h.require_cloud or chk.get("requiresSignIn") or pg.get("phoneSignature") is not None):
                why = chk.get("detail")
                # A login screen is about this session. Only a refusal of the cloud itself starts the site's
                # 24-hour memory, which would also block the transfer of a signed-in tab.
                failed = ("login_required" if why in (H.AUTH_SCREEN, H.APP_NOT_READY) or
                          (h.require_cloud and return_reason(why) in ("sign_in", "api_auth_error")) else "refused")
                if why == H.MISSING_SIGN_OUT:
                    # The site has not rejected this browser. Never give a
                    # missing menu item a site-wide 24-hour refusal.
                    failed = "unavailable"
                break
        if es is not None:
            await self.safe_close(es)
        if failed or not opened:
            for _, oes, _ in opened:
                await self.safe_close(oes)
            failed = failed or "unavailable"
            await self.route_until_answered(h.user, h.site, h.epoch, "phone", h.device, failed, failed=failed)
            h.state = "idle"
            # Keep the existing status field for static reasons. Dynamic
            # text can contain a sign-in path and is not suitable for logs.
            code = return_reason(why)
            safe_detail = why if why in ("navigation not confirmed", H.AUTH_SCREEN, H.APP_NOT_READY,
                                         "required page state was not fully imported") else code
            self.transfer_note(h.user, h.return_snapshot, "owner", code)
            self.note("kept_on_phone", user=h.user, site=h.site, failed=failed, code=code, detail=safe_detail,
                      ms=int((now() - t0) * 1000))
            return False
        h.imported = {H.cookie_wire_key(c) for c in bundle.get("cookies", []) if H.cookie_in_play(c, h.site, bundle.get("play_hosts") or ())}
        h.play_hosts = set(bundle.get("play_hosts") or ())
        if h.play_hosts:
            self.note("play_hosts", user=h.user, site=h.site, hosts=len(h.play_hosts),
                      cookies=sum(1 for c in bundle.get("cookies", []) if not H.in_site(c, h.site)))
        for key, es, imp in opened:
            h.pages[key] = {"es": es, "lock": asyncio.Lock(), "partitions": imp["partitions"], "fp": None,
                            "last": now(), "ck_keys": set(h.imported)}
            if imp.get("review"):
                h.pages[key]["review"] = imp["review"]
        h.takeover_slots = 0
        h.opening = []   # now owned by h.pages, including timeout cleanup
        # A device may close the local tab as soon as the plugin announces cloud. Stage every tab
        # in one record before that CAS. setState advances the route exactly one epoch.
        initial = {"site": h.site, "user": h.user, "pages": {}, "cookies": {}, "origins": {}}
        installed = []
        for key in h.pages:
            captured = await self.checkpoint(h, key, initial)
            if h.require_cloud:
                if captured is None:
                    raise RuntimeError("no initial state")
                review = h.pages[key].get("review")
                if review and E.origin_of(captured["url"]) != review.origin:
                    raise RuntimeError("origin changed before review")
                installed.append((captured["url"], captured["cookies"]))
        if not self.compatible_cookies(installed, h.site, required=h.imported):
            raise RuntimeError("inconsistent site cookies after load")
        initial["epoch"] = h.epoch + 1
        self.store.put_indexed("ckpt", h.user, h.site, initial)
        st, r = await self.plugin.route(h.user, h.site, h.epoch, "cloud", self.device_name, self.tier, reason)
        if st != 200:
            if 400 <= st < 500:
                self.store.drop_indexed("ckpt", h.user, h.site)
            for key in list(h.pages):
                await self.close_page(h, key)
            h.state = "idle"
            self.note("takeover_lost", user=h.user, site=h.site, status=st)
            return False
        h.epoch = (r.get("route") or {}).get("epoch", h.epoch + 1)
        h.state = "cloud"
        h.last_command = now()
        self.transfer_note(h.user, h.return_snapshot, "owner", "confirmed")
        if any(page.get("review") for page in h.pages.values()):
            self.transfer_note(h.user, h.return_snapshot, "review", "pending")
        self.note("takeover", user=h.user, site=h.site, reason=reason,
                  pages=len(h.pages), ms=int((now() - t0) * 1000),
                  since_hide_ms=int((now() - h.hide_at) * 1000) if h.hide_at else None,
                  timings=[imp["timings"] for _, _, imp in opened],
                  cookie_failed=[len(imp.get("cookie_failed") or []) for _, _, imp in opened])
        return True

    async def after_takeover(self, h):
        """A Stop or a Bring back that came while the takeover ran is applied now."""
        for key in list(h.pending_stops):
            h.pending_stops.discard(key)
            await self.stop_page(h, key)
        if h.pending_giveback:
            reason, device = h.pending_giveback
            h.pending_giveback = None
            await self.give_back(h, reason, device)
        elif h.state == "cloud" and not h.pages:
            await self.give_back(h, "task_end")

    # ---- give-back

    async def give_back(self, h, reason, device=None):
        """Finish the running steps, write the final state into the mailbox, close the pages, route → the phone.
        Every page's lock is held from before the export until the page is closed, so no queued command runs on a
        page that is going (they are released to the plugin, which publishes them to the phone)."""
        async with h.busy:
            if h.state != "cloud":
                return
            if reason in ("idle", "idle_end") and (h.queued or not h.last_command or
                                                   now() - h.last_command < (CLOUD_FIRST_IDLE_S if reason == "idle_end" else IDLE_GIVEBACK_S)):
                return                                         # a command came meanwhile: not idle (review 2, #19)
            h.state = "returning"
            t0 = now()
            held = []
            for key, p in list(h.pages.items()):
                if await self.take_lock(p, STEP_WAIT_S):
                    held.append(p["lock"])
                    continue
                # the running step did not finish: interrupt it, then give it a moment to stop
                try:
                    await p["es"].interrupt("the page is going back to the person's phone")
                except Exception:
                    pass
                if await self.take_lock(p, 5.0):
                    held.append(p["lock"])
            try:
                final = await self.final_state(h)
                if not final["pages"]:
                    # nothing exported (every export failed): the checkpoint, written after the last command, is the
                    # cloud's latest state; never replace it with a poorer one
                    ck = self.store.get("ckpt", h.user, h.site)
                    if ck and ck.get("pages"):
                        final = self.final_of_checkpoint(h.site, ck, h.epoch)
                        for page in final["pages"]:
                            if f"{page.get('bot')}/{page.get('task')}" not in (h.pages.keys() | h.lost.keys()):
                                page["ended"] = True
                if reason == "idle_end":
                    for page in final["pages"]:
                        page["ended"] = True       # cloud-first: the state comes back, no page reopens on the phone
                final["gen"] = int(now() * 1000)   # the jar's generation: the phone says which one it applied (the seed)
                self.store.put_indexed("mail", h.user, h.site, final)
                self.save_jar(h.user, h.site, final, play_hosts=sorted(h.play_hosts))
                self.store.put_indexed("ckpt", h.user, h.site, self.ckpt_of(h, final))   # kept until the route is back
                for key in list(h.pages):
                    await self.close_page(h, key)
            finally:
                for lock in held:
                    lock.release()
            await self.release_queued(h)
            st, r = await self.route_until_answered(h.user, h.site, h.epoch, "phone", device or h.device, reason)
            if self.back_on_phone(st, r):
                self.store.drop_indexed("ckpt", h.user, h.site)
                h.epoch = (r.get("route") or {}).get("epoch", h.epoch)
            # else: the checkpoint stays; a later command, giveback or restart gives the site back from it
            h.state = "idle"
            h.need = False
            h.presentation = None
            h.imported = set()
            h.passkey = {}
            h.closed = {}
            h.origin_versions.clear()
            h.lost.clear()
            # the shadow starts over from the final state the phone takes back (the cloud's latest cookies and storage):
            # a cloud start before the phone syncs again must not use what the phone had before the commit (a refresh
            # token the cloud has spent since). No page has a base: the phone's next delta is asked for a full sync.
            prior = self.shadows.pop((h.user, h.site), None)
            shadow = self.shadow(h.user, h.site)
            if self.has_document(final):
                shadow.seed(final)
            elif prior:
                self.shadows[(h.user, h.site)] = prior
            if prior:
                shadow.display = prior.display
            self.note("given_back", user=h.user, site=h.site, reason=reason, ms=int((now() - t0) * 1000), pages=len(final["pages"]),
                      route_status=st)

    @staticmethod
    async def take_lock(p, timeout):
        try:
            await asyncio.wait_for(p["lock"].acquire(), timeout)
            return True
        except asyncio.TimeoutError:
            return False

    async def final_state(self, h):
        """The site's state from every page: the jars merged (a cookie from the most recently active page wins), the
        cookies the cloud deleted since the takeover, the pages' URLs and states, and the hosts seen."""
        final = {"site": h.site, "epoch": h.epoch, "url": None, "pages": [], "cookies": [], "deleted": [], "origins": {},
                 "hosts": [], "extra_sites": []}
        extra = set()
        cookies = {}
        hosts = set()
        sh = self.shadows.get((h.user, h.site))
        if sh:
            hosts |= sh.hosts
        states = []
        # the pages of tasks that ended in the cloud first (their last state, by recency), the live pages after: a live
        # page's cookie and storage win over an ended one's
        for key, c in sorted(h.closed.items(), key=lambda kv: kv[1].get("last") or 0):
            if key not in h.pages:
                states.append((key, c["state"], True))
        last_read = [(c["last"], key, c["state"]) for key, c in h.lost.items() if key not in h.pages]
        for key, p in list(h.pages.items()):
            try:
                st, at = await asyncio.wait_for(self.capture_page(h, key, p), EXPORT_LIMIT_S), p.get("last") or 0
            except Exception as e:
                self.note("export_failed", user=h.user, site=h.site, epoch=h.epoch, error=type(e).__name__)
                st, at = p.get("state"), p.get("state_at") or 0        # its state after the last command
            st = self.reopened_state(h, key, st)
            if st:
                last_read.append((max(at, h.lost.get(key, {}).get("last") or 0), key, st))
        states += [(key, st, False) for _, key, st in sorted(last_read, key=lambda x: x[0])]
        for key, st, ended in states:
            st = self.current_origin(h, key, st)
            bot, task = key.split("/", 1)
            page = {"bot": bot, "task": task, "url": st["url"], "title": st.get("title"), "pageState": st["pageState"]}
            page["sessionStorage"] = self.tab_session(st)
            if ended:
                page["ended"] = True           # the task is over: its state comes back, its page is not reopened
            final["pages"].append(page)
            for c in st["cookies"]:
                cookies[H.cookie_wire_key(c)] = c          # later (more recently active) pages win
            final["origins"].update(st["origins"])
            if st.get("extra_site"):
                extra.add(st["extra_site"])
            host = urlparse(st["url"] or "").hostname
            if host and H.host_in_site(host, h.site):
                hosts.add(host)
        if len(final["pages"]) > 1:
            final["origins"] = self.no_shared_session(final["origins"])
        final["cookies"] = list(cookies.values())
        exported = bool(final["pages"])
        if exported:
            for k in sorted(h.imported - set(cookies)):
                name, domain, path = (k.split("|") + ["", "", "/"])[:3]
                final["deleted"].append({"name": name, "domain": domain, "path": path or "/"})
        if final["pages"]:
            final["url"] = final["pages"][-1]["url"]
        final["hosts"] = sorted(hosts)
        final["extra_sites"] = sorted(extra)
        return final

    @staticmethod
    def tab_session(state):
        url = state.get("url") or ""
        if not url.startswith(("https://", "http://")):
            return {}
        return (state["origins"].get(E.origin_of(url)) or {}).get("sessionStorage") or {}

    @staticmethod
    def no_shared_session(origins):
        return {o: {**v, "sessionStorage": {}} for o, v in origins.items() if isinstance(v, dict)}

    @staticmethod
    def final_of_checkpoint(site, ck, epoch=None):
        """A mailbox bundle from a checkpoint (the state after the last command)."""
        cookies = ck.get("cookies") or {}
        deleted = list(ck.get("deleted") or [])
        if not deleted and ck.get("imported"):
            for k in sorted(set(ck["imported"]) - set(cookies)):
                name, domain, path = (k.split("|") + ["", "", "/"])[:3]
                deleted.append({"name": name, "domain": domain, "path": path or "/"})
        pages = list((ck.get("pages") or {}).values())
        origins = ck.get("origins") or {}
        if len(pages) > 1:
            origins = Cloud.no_shared_session(origins)
        return {"site": site, "epoch": epoch if epoch is not None else ck.get("epoch"), "url": pages[-1].get("url") if pages else None,
                "pages": pages, "cookies": list(cookies.values()), "deleted": deleted, "origins": origins,
                "hosts": ck.get("hosts") or sorted({urlparse(p.get("url") or "").hostname for p in pages
                                                    if urlparse(p.get("url") or "").hostname})}

    @staticmethod
    def origin_bots(final):
        # Multiple tabs may share origin storage. Preserve its provenance
        # only when they agree. Old records without an owner stay cookie-only.
        owners = {}
        for page in final.get("pages") or []:
            if not isinstance(page.get("url"), str):
                continue
            origin = E.origin_of(page["url"])
            if origin in (final.get("origins") or {}):
                owners.setdefault(origin, set()).add(page.get("bot"))
        return {o: next(iter(bots)) for o, bots in owners.items() if len(bots) == 1 and all(bots)}

    @staticmethod
    def site_cookie_values(cookies, site):
        return {H.cookie_key(c): c.get("value") for c in cookies if H.in_site(c, site) and H.unexpired(c)}

    @staticmethod
    def has_document(final):
        # A new context starts at about:blank. An abandoned open is not a
        # site logout and must not replace the previous encrypted state.
        return any(isinstance(page.get("url"), str) and page["url"].startswith(("https://", "http://"))
                   for page in final.get("pages", []))

    def save_jar(self, user, site, final, **extra):
        if not self.has_document(final):
            return
        previous = self.store.get("jar", user, site) or {}
        # A stale phone must not fill a key that has been explicitly
        # removed, even after another give-back or a worker restart.
        deleted = set(previous.get("deleted_keys") or [])
        deleted.update(H.cookie_wire_key(c) for c in previous.get("cookies", []) if H.in_site(c, site))
        deleted.update(H.cookie_wire_key(c) for c in final.get("deleted", []) if H.in_site(c, site))
        deleted.difference_update(H.cookie_wire_key(c) for c in final["cookies"] if H.unexpired(c))
        self.store.put("jar", user, site, {"cookies": final["cookies"], "origins": final["origins"],
                                           "origin_bots": self.origin_bots(final), "t": now(), "gen": final["gen"],
                                           "deleted_keys": sorted(deleted), **extra})

    def invalidate_saved_origin(self, user, site, origins):
        # Record the invalidation durably. A restart or shadow eviction
        # after a phone logout must not revive the cloud's previous login.
        if not origins:
            return
        saved = self.store.get("jar", user, site)
        if not saved or not origins.intersection(saved.get("origins") or {}):
            return
        for o in origins:
            (saved.get("origins") or {}).pop(o, None)
            (saved.get("origin_bots") or {}).pop(o, None)
        saved.pop("restart", None)
        self.store.put("jar", user, site, saved)

    @staticmethod
    async def prime_shared(es, origin, data):
        if (not isinstance(data, dict) or data.get("error") or data.get("idbSkipped")
                or data.get("storageIncomplete") or data.get("nonExtractableKeys")):
            return False
        state = data.get("pageState") or {}
        if state.get("url") and E.origin_of(state["url"]) != origin:
            return False
        shared = {k: data[k] for k in ("localStorage", "indexedDB", "cacheStorage") if data.get(k)}
        if not shared:
            return False
        report = await es.prime_origin(origin, shared)
        if not isinstance(report, dict) or report.get("errors") or report.get("error"):
            raise RuntimeError("persistent storage import incomplete")
        return True

    async def prime_fresh(self, es, h, task, jar, cookies):
        # Only a complete state of this agent on this user's
        # exact origin may follow it to a new topic, never fields or tab data.
        url = task.get("url") or ""
        if (not hasattr(es, "prime_origin") or not H.page_url_in_site(url, h.site)
                or getattr(h, "storage_changed", False)):
            return
        origin = E.origin_of(url)
        address = urlparse(origin)
        bot = task.get("bot")
        if not bot or address.username is not None or address.password is not None:
            return
        shadow = self.shadows.get((h.user, h.site))
        if shadow and origin in shadow.phone_writers:
            binding = shadow.phone_writers[origin]
            if not binding or binding[0] != bot or binding[1] != shadow.last_writer:
                return
            if h.seed_device and h.seed_device != binding[1]:
                return
            data = shadow.origins.get(origin)
            expected = binding[2]
        else:
            if (jar.get("origin_bots") or {}).get(origin) != bot:
                return
            data = (jar.get("origins") or {}).get(origin)
            expected = jar.get("cookies", [])
        if self.site_cookie_values(expected, h.site) != self.site_cookie_values(cookies, h.site):
            return
        if await self.prime_shared(es, origin, data):
            self.note("origin_restored", user=h.user, site=h.site)

    @staticmethod
    def restart_page(jar, bundle, commit_epoch, key, url, site):
        """A cloud-first restart can return state without a tab. Only resume a matching live task on
        the very next commit (cloud → phone → committed) and only for the same document and session."""
        restart = jar.get("restart") or {}
        if restart.get("epoch") != commit_epoch - 2 or now() >= restart.get("until", 0):
            return None
        ps = (restart.get("pages") or {}).get(key)
        if not isinstance(ps, dict) or ps.get("url") != url or not H.page_url_in_site(url, site):
            return None

        def site_cookies(data):
            return {H.cookie_wire_key(c): c.get("value") for c in data.get("cookies", []) if H.in_site(c, site)}

        if site_cookies(jar) != site_cookies(bundle):
            return None  # a device seeded a different login
        return ps

    def ckpt_of(self, h, final):
        return {"site": h.site, "user": h.user, "device": h.device, "epoch": h.epoch,
                "pages": {f"{p['bot']}/{p['task']}": p for p in final["pages"]},
                "cookies": {H.cookie_wire_key(c): c for c in final["cookies"]}, "origins": final["origins"],
                "deleted": final.get("deleted") or [], "hosts": final.get("hosts") or []}

    async def release_queued(self, h):
        """Commands acked but not run (waiting for a page that went): back to the plugin, which holds them and
        publishes them with the route's change."""
        for cid in list(h.queued):
            h.queued.pop(cid, None)
            st, _ = await self.plugin.release(cid, self.device_name, h.epoch)
            self.note("released", user=h.user, site=h.site, id=cid[:8], status=st)

    @staticmethod
    def shared_scope(h, key, st):
        url = st.get("url") or ""
        if H.page_url_in_site(url, h.site):
            origin = E.origin_of(url)
            if origin in st.get("origins", {}):
                return key.split("/", 1)[0], origin
        return None

    @staticmethod
    def current_origin(h, key, st):
        scope = Cloud.shared_scope(h, key, st)
        latest = h.origin_versions.get(scope)
        if not latest or st.get("_origin_revision") == latest["revision"]:
            return st
        # Adding a preference leaves the login compatible. The page keeps
        # its own fields and sessionStorage, never the sibling's. Invalidate
        # them only across a change to the account or an actual conflict.
        origin = scope[1]
        prior = st.get("_origin_revision")
        compatible = prior is not None and prior >= latest["min_revision"]
        shared = dict(latest["data"])
        if compatible:
            original = st["origins"][origin]
            for field in ("pageState", "sessionStorage"):
                if field in original:
                    shared[field] = original[field]
        return {**st, "origins": {origin: shared}, "cookies": latest["cookies"],
                "pageState": st.get("pageState") if compatible else None, "_origin_revision": latest["revision"]}

    async def capture_page(self, h, key, page, initial=False):
        epoch = h.epoch
        st = await H.export_state(page["es"], h.site, page.get("partitions"), h.play_hosts)
        scope = self.shared_scope(h, key, st)
        page["last_origin"] = scope[1] if scope is not None else None
        if scope is None:
            return st
        origin = scope[1]
        full = st["origins"][origin]
        data = {k: full[k] for k in ("localStorage", "indexedDB", "cacheStorage", "error", "idbSkipped",
                                     "nonExtractableKeys", "storageIncomplete") if k in full}
        cookies = [c for c in st.get("cookies", []) if H.in_site(c, h.site) and H.unexpired(c)]
        # Cache-only changes never revoke a draft, sessionStorage or an
        # active tab. The cache is still included in the disk checkpoint.
        identity = {k: v for k, v in data.items() if k != "cacheStorage"}
        fp = await asyncio.to_thread(H.fingerprint, {"cookies": cookies, "origins": {origin: identity}})
        if epoch != h.epoch:
            raise RuntimeError("site changed during capture")
        latest = h.origin_versions.get(scope)
        seen = page.setdefault("origin_versions", {})
        base = seen.get(origin)
        # Multiple tabs can arrive in one atomic transfer. They all
        # started from the imported jar. A first load may have added a
        # preference, but an inconsistent login must keep the phone in control.
        if initial and latest and base is None and fp != latest["fingerprint"]:
            prior = self.site_cookie_values(latest["cookies"], h.site)
            actual = self.site_cookie_values(cookies, h.site)
            if (identity != latest["identity"] or any(prior[k] != actual[k] for k in prior.keys() & actual.keys())
                    or any(H.cookie_wire_key(c) in h.imported for c in latest["cookies"] + cookies
                           if H.cookie_key(c) in prior.keys() ^ actual.keys())):
                raise RuntimeError("inconsistent site state in transfer")
            missing = [c for c in latest["cookies"] if H.cookie_key(c) not in actual]
            if missing:
                installed = await page["es"].set_cookies(missing)
                if not isinstance(installed, dict) or installed.get("failed"):
                    raise RuntimeError("shared cookies not accepted")
                st["cookies"].extend(missing)
                cookies.extend(missing)
                fp = await asyncio.to_thread(H.fingerprint, {"cookies": cookies, "origins": {origin: identity}})
            base = latest["revision"]
        if base is not None:
            st["_origin_revision"] = base
        observed = page.setdefault("observed_logins", {})
        before = observed.get(origin)
        values = self.site_cookie_values(cookies, h.site)
        observed[origin] = (fp, values)
        # Multiple tabs may independently add preferences to an identical
        # cookie base. A read or close of a stale tab never counts as a write.
        concurrent_cookie_write = False
        min_revision = 0
        if latest:
            min_revision = latest["min_revision"]
            prior = self.site_cookie_values(latest["cookies"], h.site)
            if before and before[1] != values and latest["identity"] == identity:
                concurrent_cookie_write = (all(k in prior and prior[k] == v for k, v in before[1].items())
                                           and all(k in before[1] or k in values for k in prior))
            # A stale sibling can still delete a cookie whose value is
            # unchanged in the newer revision. Do not copy its older values
            # over unrelated writes made by the other tab.
            if (before and base != latest["revision"] and latest["identity"] == identity
                    and values.items() < before[1].items() and not concurrent_cookie_write):
                gone = {k for k in before[1].keys() - values.keys() if prior.get(k) == before[1][k]}
                if gone:
                    kept = [c for c in latest["cookies"] if H.cookie_key(c) not in gone]
                    signature = H.fingerprint({"cookies": kept, "origins": {origin: identity}})
                    revision = latest["revision"] + 1
                    h.origin_versions[scope] = {**latest, "cookies": kept, "revision": revision,
                                                "min_revision": revision, "fingerprint": signature}
                return self.current_origin(h, key, st)
        if not latest or (fp != latest["fingerprint"] and (base == latest["revision"] or concurrent_cookie_write)):
            revision = (latest["revision"] if latest else 0) + 1
            if latest and (latest["identity"] != identity or any(k not in values or values[k] != v for k, v in prior.items())):
                min_revision = revision
            latest = h.origin_versions[scope] = {"revision": revision, "fingerprint": fp, "identity": identity,
                                               "cookies": cookies, "data": data, "min_revision": min_revision}
        elif base is not None and fp != latest["fingerprint"] and before and fp != before[0] and not latest.get("conflict"):
            # Divergent writes from two old documents cannot prove either
            # identity. A fresh task must start without those credentials.
            # A page that never had this login (no base) says nothing about it.
            revision = latest["revision"] + 1
            latest = h.origin_versions[scope] = {"revision": revision, "fingerprint": None, "identity": {},
                                               "cookies": [], "data": {}, "min_revision": revision, "conflict": True}
        if fp == latest["fingerprint"]:
            seen[origin] = latest["revision"]
            st["_origin_revision"] = latest["revision"]
            latest["data"] = data
        return self.current_origin(h, key, st)

    @staticmethod
    def stale_tab(h, key, page):
        origin = page.get("last_origin")
        current = h.origin_versions.get((key.split("/", 1)[0], origin))
        return current is not None and page.get("origin_versions", {}).get(origin, 0) < current["min_revision"]

    async def close_page(self, h, key, keep=False):
        """Closes a page. `keep`: the task ended in the cloud (the bot's close, a Stop) while the hold stays: its last
        state (cookies, its origin's storage, url and page state) is kept for the give-back, so a task-end mailbox
        carries what the cloud changed (a rotated refresh token) instead of nothing."""
        p = h.pages.pop(key, None)
        if p:
            h.transient_slots += 1
            try:
                if keep:
                    try:
                        st = await asyncio.wait_for(self.capture_page(h, key, p), EXPORT_LIMIT_S)
                        h.closed[key] = {"state": st, "last": p.get("last") or now()}
                    except (Exception, asyncio.TimeoutError) as e:
                        self.note("export_failed", user=h.user, site=h.site, epoch=h.epoch, error=type(e).__name__)
                        if p.get("state"):
                            h.closed[key] = {"state": p["state"], "last": p["state_at"]}
            finally:
                try:
                    await self.safe_close(p["es"])
                finally:
                    h.transient_slots -= 1

    async def drop_frozen(self, h, key):
        """A page whose engine stopped answering: out of the hold at once, closed without reading it. Its last state
        stays, for the next open or the way back to the phone."""
        p = h.pages.pop(key)
        before = h.lost.pop(key, None)
        last = {"state": p["state"], "last": p["state_at"]} if p.get("state") else before
        if before and last and last is not before and self.shared_scope(h, key, last["state"]) is None:
            last = before                                # reopened, but never got back to the site
        if last:
            (h.closed if p.get("closing") else h.lost)[key] = last      # closing: the person stopped the task
        h.transient_slots += 1

        async def close():
            try:
                await asyncio.wait_for(self.safe_close(p["es"]), 20)
            except asyncio.TimeoutError:
                self.note("close_timeout", user=h.user, site=h.site)
            finally:
                h.transient_slots -= 1
        task = asyncio.create_task(close())
        self.closing.add(task)
        task.add_done_callback(self.closing.discard)

    @staticmethod
    def end_lost(h, key):
        """The task of a frozen page is over: its state still goes back, its page is not reopened."""
        last = h.lost.pop(key, None)
        if last:
            h.closed[key] = last
        return last is not None

    def reopened_state(self, h, key, st):
        """A page opened again after a freeze that is not on the site (yet): the site's data is still the lost page's."""
        lost = h.lost.get(key)
        if not lost or (st and self.shared_scope(h, key, st) is not None):
            return st
        old = self.current_origin(h, key, lost["state"])
        if not st or not str(st.get("url") or "").startswith("http"):
            return old
        cookies = {H.cookie_wire_key(c): c for c in [*old["cookies"], *st["cookies"]]}
        return {**st, "cookies": list(cookies.values()), "origins": {**old["origins"], **st["origins"]}}

    async def lost_login(self, h, key, bundle, origin):
        """For the page a bot opens after one of its pages froze: (cookies, {origin: storage}, {origin: revision}), or
        None when it has no frozen page. The phone's shadow has only what the site had before the cloud used it.
        Everything is this bot's own (each bot may be signed in to its own account): the latest storage of every origin,
        and the cookies of its live and frozen pages, the newest winning. A page another tab signed out or refreshed
        after brings that tab's cookies (`current_origin`): cookies and storage are always of one login."""
        bot = key.split("/", 1)[0]
        if not any(k.split("/", 1)[0] == bot for k in h.lost):
            return None
        jars = []
        live = [p for k, p in h.pages.items() if k.split("/", 1)[0] == bot and not p.get("closing")]
        if live:                         # first: it reads the live tab again, which may have refreshed the login since
            try:
                jars.append((max(p.get("last") or 0 for p in live),
                             await self.cookies_for_new_page(h, key, bundle, origin=origin, shared={}, versions={})))
            except asyncio.TimeoutError:                     # stuck too: as it was after its last command
                jars += [(p["state_at"], self.current_origin(h, k, p["state"])["cookies"]) for k, p in h.pages.items()
                         if p in live and p.get("state")]
        jars += [(c["last"], self.current_origin(h, k, c["state"])["cookies"]) for k, c in h.lost.items()
                 if k.split("/", 1)[0] == bot]
        cookies = {}
        for _, jar in sorted(jars, key=lambda x: x[0]):
            cookies.update({H.cookie_wire_key(c): c for c in jar
                            if H.unexpired(c) and H.cookie_in_play(c, h.site, h.play_hosts)})
        known = {o: v for (b, o), v in h.origin_versions.items() if b == bot}
        return (list(cookies.values()), {o: v["data"] for o, v in known.items() if v["data"]},
                {o: v["revision"] for o, v in known.items()})      # it continues these logins: no stale tab

    @staticmethod
    async def safe_close(es):
        try:
            await es.close()
        except Exception:
            pass

    async def checkpoint(self, h, key, initial=None):
        """Build a takeover batch or persist one tab's changed URL, form, cookies or storage."""
        p = h.pages.get(key)
        if not p:
            return
        began = time.monotonic()
        try:
            st = await self.capture_page(h, key, p, initial=initial is not None)
        except Exception as exc:
            self.transfer_note(h.user, h.return_snapshot, "checkpoint", "capture_failed")
            self.note("capture_failed", user=h.user, epoch=h.epoch, error=type(exc).__name__,
                      ms=int((time.monotonic() - began) * 1000))
            if initial is not None:
                raise
            return
        fp = await asyncio.to_thread(H.fingerprint, st)
        if h.pages.get(key) is not p:
            return
        st = self.current_origin(h, key, st)
        if key in h.lost:
            if self.shared_scope(h, key, st) is None:
                return                                   # reopened, but not on the site yet: the lost state stays the latest
            h.lost.pop(key)
        p["state"], p["state_at"] = st, now()
        if fp == p.get("fp") and not self.stale_tab(h, key, p):
            return
        ck = initial if initial is not None else self.store.get("ckpt", h.user, h.site)
        if ck is None:
            ck = {"site": h.site, "user": h.user, "pages": {}, "cookies": {}, "origins": {}}
        bot, task = key.split("/", 1)
        scope = self.shared_scope(h, key, st)
        version = h.origin_versions.get(scope)
        if version:
            stamps = ck.setdefault("origin_revisions", {})
            # Atomically retire the obsolete tab-only fields as soon as
            # the login changes, even if a different tab is never read again.
            for old_key, old in ck["pages"].items():
                if (old_key != key and E.origin_of(old.get("url") or "") == scope[1]
                        and stamps.get(old_key, 0) < version["min_revision"]):
                    old["pageState"] = None
                    old["sessionStorage"] = {}
            stamps[key] = version["revision"]
        ck["pages"][key] = {"bot": bot, "task": task, "url": st["url"], "pageState": st["pageState"],
                            "sessionStorage": self.tab_session(st)}
        cookies = {H.cookie_wire_key(c): c for c in st["cookies"]}
        # A first response can delete an imported cookie. Never infer a
        # deletion from an unobserved cookie on a sibling host.
        known = set(p.get("ck_keys", ()))
        if version:
            keys_by_origin = ck.setdefault("origin_cookies", {}).setdefault(bot, {})
            known.update(keys_by_origin.get(scope[1], ()))
            keys_by_origin[scope[1]] = sorted(cookies)
        for gone in known - cookies.keys():
            ck["cookies"].pop(gone, None)
        ck["cookies"].update(cookies)
        ck["origins"].update(st["origins"])
        ck["epoch"], ck["device"] = h.epoch, h.device
        ck["imported"] = sorted(h.imported)
        ck["saved_at"] = now()
        # A restarted worker may receive the next command before the phone reconnects. Carry the
        # same expiry inside the sealed active checkpoint, never in the mailbox or persistent site jar.
        shadow = self.shadows.get((h.user, h.site))
        if h.cloud_first and shadow and shadow.recent_display()[0]:
            ck["display"] = shadow.display
        else:
            ck.pop("display", None)
        if initial is None:
            self.store.put_indexed("ckpt", h.user, h.site, ck)
        p["fp"], p["ck_keys"] = fp, set(cookies)
        return st

    async def give_back_checkpoint(self, user, site, ck, epoch=None, device=None, failed="cloud_restarted"):
        """A site held without a live page (a restart, the engine gone): its checkpoint into the mailbox, the route →
        the phone. The checkpoint is dropped only once the route is the phone's. True when it is."""
        final = self.final_of_checkpoint(site, ck, epoch)
        # as give_back: a generation, and the jar from the checkpoint (it holds tokens rotated since the jar was
        # written: the next cloud-first start must not replay spent ones, review 2, #8)
        final["gen"] = int(now() * 1000)
        self.store.put_indexed("mail", user, site, final)
        extra = {}
        if failed == "cloud_restarted" and ck.get("saved_at"):
            # The next command supplies the URL. Never initiate navigation from the checkpoint or
            # seed a fresh task with another task's fields. A normal give-back replaces this record.
            extra["restart"] = {"epoch": final["epoch"], "until": ck["saved_at"] + CLOUD_FIRST_IDLE_S,
                              "pages": {k: p["pageState"] for k, p in ck["pages"].items()
                                        if not p.get("ended") and isinstance(p.get("pageState"), dict) and
                                        p["pageState"].get("url") == p.get("url") and H.page_url_in_site(p.get("url"), site)}}
        self.save_jar(user, site, final, **extra)
        st, r = await self.route_until_answered(user, site, epoch if epoch is not None else (ck.get("epoch") or 0), "phone",
                                                device or ck.get("device") or "", failed, failed=failed)
        back = self.back_on_phone(st, r)
        if not back and st == 409 and (r.get("route") or {}).get("device") == self.device_name:
            # the route is still this tier's at a later epoch (a takeover finished after the checkpoint)
            ep = (r.get("route") or {}).get("epoch")
            st, r = await self.route_until_answered(user, site, ep, "phone", device or ck.get("device") or "", failed, failed=failed)
            back = self.back_on_phone(st, r)
        if back:
            saved = ck.get("display")
            if st == 200 and failed == "cloud_restarted" and saved and saved[0] > now():
                expires, settings, viewport = saved
                shadow = self.shadow(user, site)
                if not shadow.recent_display()[0]:
                    shadow.remember_display(E.start_profile(settings), viewport, expires=expires)
            self.store.drop_indexed("ckpt", user, site)
        return back, st

    async def give_back_checkpoints(self):
        """At start: sites a crashed or restarted service held go back to the phone from their checkpoints. A site
        whose route call fails keeps its checkpoint and is tried again (and at the next start)."""
        await asyncio.sleep(1.0)
        delay = 5.0
        for _ in range(12):
            left = 0
            for user, site, ck in self.store.all("ckpt"):
                h = self.holds.get((user, site))
                if h and (h.pages or h.state in ("moving", "returning")):
                    continue                                   # a live hold of this run writes its own
                back, st = await self.give_back_checkpoint(user, site, ck)
                self.note("restart_give_back", user=user, site=site, route_status=st, back=back)
                left += 0 if back else 1
            if not left:
                return
            await asyncio.sleep(delay)
            delay = min(60.0, delay * 2)

    async def orphan(self, user, site, epoch, device=""):
        """The plugin says this tier holds a site this process has no page of (it restarted, or its engine went): the
        site goes back to the phone, from its checkpoint when there is one."""
        h = self.holds.get((user, site))
        if h and (h.pages or h.state in ("moving", "returning", "committed")):
            return
        ck = self.store.get("ckpt", user, site)
        if ck:
            back, st = await self.give_back_checkpoint(user, site, ck, epoch=epoch, device=device)
        else:
            st, r = await self.route_until_answered(user, site, epoch, "phone", device, "cloud_restarted", failed="cloud_restarted")
        self.note("orphan_given_back", user=user, site=site, epoch=epoch, route_status=st)

    async def engine_lost(self):
        """The engine process ended (the Mac helper crashed): its pages are gone. Every site with pages goes back to
        the phone from its checkpoint (cloud_restarted); the engine restarts itself."""
        for h in list(self.holds.values()):
            if not h.pages and h.state != "moving":
                continue
            for key in list(h.pages):
                h.pages.pop(key, None)                      # the sessions died with the process
            h.queued.clear()
            if h.state in ("cloud", "returning"):
                epoch, device = h.epoch, h.device
                h.state = "idle"
                asyncio.create_task(self.orphan(h.user, h.site, epoch, device))
        self.note("engine_lost")

    # ---- plugin → service

    async def body(self, req):
        self.auth.check_secret(req)
        return await req.json() if req.can_read_body else {}

    def adopt(self, h, b):
        """The plugin's committed body: the site waits for a takeover."""
        h.state, h.epoch, h.device = "committed", int(b.get("epoch") or 0), b.get("device") or ""
        h.hide_at = (b.get("hide_at") or now() * 1000) / 1000.0
        h.tasks = b.get("tasks") or []
        h.eval = b.get("eval") or {}
        h.need = bool(b.get("need"))
        h.pending_giveback, h.pending_stops = None, set()
        h.passkey = {}
        h.closed = {}
        h.origin_versions.clear()
        h.lost.clear()
        h.cloud_first = bool(b.get("cloud_first"))
        h.require_cloud = bool(b.get("require_cloud"))
        h.return_snapshot = b.get("return_snapshot")
        h.review_task = b.get("review_task")
        self.transfer_note(h.user, h.return_snapshot, "commit", "received")
        h.fresh = set(b.get("fresh") or [])
        wait = int(b.get("seed_wait_ms") or 0)
        h.seed_from = now()
        h.seed_until = now() + min(wait, 5000) / 1000.0 if wait > 0 else 0.0
        h.seeded = False
        h.seed_device = None
        h.storage_changed = False
        h.presentation = None
        early = self.early_seeds.pop((h.user, h.site), None)
        if early and early[0] == h.epoch and now() - early[2] < 30:
            self.apply_seed(h.user, h.site, early[1])

    async def h_committed(self, req):
        b = await self.body(req)
        h = self.hold(b["user_id"], b["site"])
        epoch = int(b.get("epoch") or 0)
        if h.state in ("moving", "cloud", "returning") or (h.state == "committed" and epoch < h.epoch):
            return web.json_response({"ok": True, "state": h.state})
        # Idle site keys may have expired in the plugin. Its CAS arbitrates a
        # new commit. Only deduplicate a still-pending generation here.
        if h.state == "committed" and epoch == h.epoch:
            h.need = h.need or bool(b.get("need"))
            # An older plugin can omit seed_wait_ms from an early need.
            # Preserve the first deadline and never discard a received seed.
            wait = min(int(b.get("seed_wait_ms") or 0), 5000)
            if wait > 0 and not h.seed_until:
                h.seed_until = h.seed_from + wait / 1000.0
            return web.json_response({"ok": True, "state": h.state})
        self.adopt(h, b)
        self.note("committed", user=h.user, site=h.site, tasks=len(h.tasks), epoch=h.epoch)
        return web.json_response({"ok": True})

    async def h_need(self, req):
        b = await self.body(req)
        h = self.hold(b["user_id"], b["site"])
        if h.state == "committed" and int(b.get("epoch") or h.epoch) == h.epoch:
            h.need = True
        elif h.state == "idle" and b.get("tasks") is not None and int(b.get("epoch") or 0) > h.epoch:
            # the plugin's route is committed and this process does not know it (a restart since the commit): the
            # need carries the committed body
            self.adopt(h, b)
            h.need = True
            self.note("committed", user=h.user, site=h.site, tasks=len(h.tasks), epoch=h.epoch, from_need=True)
        return web.json_response({"ok": True, "state": h.state})

    async def h_unfenced(self, req):
        b = await self.body(req)
        h = self.hold(b["user_id"], b["site"])
        if h.state == "committed":
            h.state, h.need = "idle", False
            h.presentation = None
            h.pending_giveback, h.pending_stops = None, set()
            self.note("unfenced", user=h.user, site=h.site, after_ms=int((now() - h.hide_at) * 1000))
        return web.json_response({"ok": True, "state": h.state})

    async def h_giveback(self, req):
        b = await self.body(req)
        user, site = b["user_id"], b["site"]
        h = self.hold(user, site)
        reason, device = b.get("reason") or "person", b.get("device")
        if h.state == "cloud":
            asyncio.create_task(self.give_back(h, reason, device))
            return web.json_response({"ok": True, "state": "returning"}, status=202)
        if h.state in ("committed", "moving"):
            # the takeover is running (the plugin already reads moving): given back as soon as it ends
            h.pending_giveback = (reason, device)
            return web.json_response({"ok": True, "state": h.state, "pending": True}, status=202)
        if h.state == "idle" and not h.pages:
            asyncio.create_task(self.orphan(user, site, int(b.get("epoch") or 0), device or ""))
            return web.json_response({"ok": True, "state": "idle", "orphan": True}, status=202)
        return web.json_response({"ok": True, "state": h.state})

    async def h_stop(self, req):
        b = await self.body(req)
        user, key = b["user_id"], f"{b['bot']}/{b.get('task') or ''}"
        stopped = None
        for (u, site), h in list(self.holds.items()):
            if u != user or (b.get("site") and site != b["site"]):
                continue
            for cid, target in h.preparing.items():
                if target == key:
                    h.cancelled.add(cid)
                    h.stopped_before_open.add(cid)
                    stopped = key
            had_task = any(f"{t['bot']}/{t['task']}" == key for t in h.tasks)
            h.tasks = [t for t in h.tasks if f"{t['bot']}/{t['task']}" != key]
            if h.state == "moving" or (h.state == "committed" and h.busy.locked()):
                h.pending_stops.add(key)                 # closed when the takeover ends
                stopped = key
            elif key in h.pages:
                await self.stop_page(h, key)
                stopped = key
                if not h.pages and h.state == "cloud":
                    asyncio.create_task(self.give_back(h, "task_end"))
            elif self.end_lost(h, key):
                stopped = key
                if not h.pages and h.state == "cloud":
                    asyncio.create_task(self.give_back(h, "task_end"))
            elif had_task:
                stopped = key
        return web.json_response({"ok": True, "stopped": stopped})

    async def stop_page(self, h, key):
        p = h.pages.get(key)
        if not p:
            return
        p["closing"] = True           # commands queued on its lock answer stopped instead of running
        try:
            await p["es"].interrupt("the person stopped the task")
        except Exception:
            pass
        got = await self.take_lock(p, 5.0)
        try:
            try:
                await asyncio.wait_for(self.checkpoint(h, key), EXPORT_LIMIT_S)
            except asyncio.TimeoutError:
                self.note("checkpoint_error", user=h.user, site=h.site, error="TimeoutError", epoch=h.epoch)
                if h.pages.get(key) is p:
                    await self.drop_frozen(h, key)
            await self.close_page(h, key, keep=True)
            self.end_lost(h, key)
        finally:
            if got:
                p["lock"].release()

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
            if cid in h.queued or cid in h.preparing:
                h.cancelled.add(cid)                     # never runs; answered cancelled when its turn comes
                return web.json_response({"ok": True, "outcome": "cancelled_queued"})
            for key, p in h.pages.items():
                if p.get("running") == cid:
                    try:
                        await p["es"].interrupt("the bot cancelled the command")
                    except Exception:
                        pass
                    return web.json_response({"ok": True, "outcome": "cancel_requested_running"})
        # not here yet (forwarded while the takeover finishes): answered cancelled when it arrives
        for h in self.holds.values():
            if h.state in ("moving", "committed") and h.user == b.get("user_id"):
                h.cancelled.add(cid)
        return web.json_response({"ok": True, "outcome": "not_running"})

    def page_events(self, h, key):
        """What a cloud page reports (observer.js through __relayNotify): a WebAuthn request (navigator.credentials
        get/create with publicKey, refused in the page) marks the page; its command hands the page back to the phone,
        which holds the passkey. Only the origin is kept."""
        def on(ev):
            body = ev.get("body") if isinstance(ev, dict) else None
            if isinstance(body, dict) and body.get("type") == "passkey":
                if key not in h.passkey:
                    self.note("passkey", user=h.user, site=h.site, page=key, origin=str(body.get("origin") or "")[:200])
                h.passkey[key] = str(body.get("origin") or "")[:200]
        return on

    def passkey_result(self, h, key):
        """The command's answer when its page asked for a passkey: needs_person, with a hand-over the phone shows when
        the site comes back (the service gives it back with reason handover)."""
        origin = h.passkey.get(key) or h.site
        msg = "The site asked for your passkey. It is on your phone: confirm there."
        return {"ok": False, "error": "needs_person", "handover_kind": "passkey",
                "handover_id": "pk-" + secrets.token_hex(12), "handover_message": msg,
                "outcome": f"{origin} asked for a passkey, which is on the person's phone: the page goes back to their phone "
                           "with a hand-over to confirm there; wait for the person, then read the page again"}

    @staticmethod
    def eval_grant(h, key):
        """The phone's eval grant for a task page. It is the bot's in substance (trusted = its Always Allow; origins =
        its per-site grants), so a task that joined the hold after the commit takes another task's of the same bot."""
        grants = h.eval or {}
        if key in grants:
            return grants[key] or {}
        bot = key.split("/", 1)[0] + "/"
        for k, g in grants.items():
            if k.startswith(bot) and g:
                return g
        return {}

    async def h_status(self, req):
        self.auth.check_secret(req)
        user = req.query.get("user_id")
        pages = []
        for (u, site), h in self.holds.items():
            if user and u != user:
                continue
            for key in list(h.pages):
                bot, task = key.split("/", 1)
                try:
                    url = (await h.pages[key]["es"].url()).get("url")
                except Exception:
                    url = None
                pages.append({"site": site, "bot": bot, "task": task, "url": url, "tier": self.tier, "state": h.state})
        return web.json_response({"pages": pages, "holds": [h.summary() for (u, _), h in self.holds.items() if not user or u == user],
                                  "events": [e for e in self.events if not user or e.get("user") == user][-int(req.query.get("n", 50)):]})

    # ---- running a bot command

    async def cookies_for_new_page(self, h, key, bundle, *, origin=None, shared=None, versions=None):
        """A second tab of the same bot gets the live site's jar. The phone's
        shadow predates redirects, rotations and sign-outs in the first tab.
        Never add a deleted cookie back from that shadow or copy tab storage."""
        bot = key.split("/", 1)[0]
        siblings = [(k, p) for k, p in h.pages.items() if k != key and k.split("/", 1)[0] == bot
                    and not p.get("closing")]
        if not siblings:
            return [c for c in bundle.get("cookies", []) if H.unexpired(c) and
                    H.cookie_in_play(c, h.site, bundle.get("play_hosts") or ())]
        siblings.sort(key=lambda pair: pair[1].get("last") or 0, reverse=True)
        source, page = siblings[0]
        epoch = h.epoch
        site_cookies = None
        if origin is not None:
            for candidate, tab in siblings:
                if tab.get("last_origin") == origin:
                    source, page = candidate, tab
                    break
            if page is not siblings[0][1]:
                recent_key, recent = siblings[0]
                site_cookies = await asyncio.wait_for(recent["es"].cookies(), 4)
                if h.pages.get(recent_key) is not recent or recent.get("closing"):
                    raise RuntimeError("other tab moved during import")
        if origin and shared is not None and await self.take_lock(page, 4):
            try:
                current = (await page["es"].url()).get("url") or ""
                if E.origin_of(current) == origin:
                    state = await asyncio.wait_for(self.capture_page(h, source, page), 12)
                    jar = state["cookies"]
                    if site_cookies is not None:
                        # A newer tab on a different host may have changed a
                        # domain cookie. Never attach that login to old data.
                        host = urlparse(origin).hostname
                        relevant = lambda rows: self.site_cookie_values(
                            (c for c in rows if H.host_matches(c.get("domain"), host)), h.site)
                        if relevant(site_cookies) != relevant(jar):
                            raise RuntimeError("site session changed on another host")
                    if E.origin_of(state["url"]) == origin:
                        shared.update(state["origins"].get(origin) or {})
                        if versions is not None and state.get("_origin_revision"):
                            versions[origin] = state["_origin_revision"]
                else:
                    jar = await asyncio.wait_for(page["es"].cookies(), timeout=4)
            finally:
                page["lock"].release()
        elif origin and shared is not None:
            raise RuntimeError("the active tab is still changing")
        else:
            jar = await asyncio.wait_for(page["es"].cookies(), timeout=4)
        if h.epoch != epoch or h.state != "cloud" or h.pages.get(source) is not page or page.get("closing"):
            raise RuntimeError("the page closed or moved while opening another tab")
        allowed = []
        partitions = page.get("partitions") or {}
        for cookie in jar:
            if H.unexpired(cookie) and H.cookie_in_play(cookie, h.site, h.play_hosts):
                c = dict(cookie)
                partition = partitions.get(H.cookie_key(c))
                if partition and not c.get("partition"):
                    c["partition"] = partition
                allowed.append(c)
        return allowed

    async def run_command(self, h, cmd, epoch):
        cid = cmd.get("id")
        if cid in h.preparing or cid in h.queued:
            return
        h.preparing[cid] = f"{cmd.get('bot_user_id')}/{cmd.get('task') or ''}"
        try:
            await self._run_command(h, cmd, epoch)
        finally:
            h.preparing.pop(cid, None)
            h.stopped_before_open.discard(cid)
            h.cancelled.discard(cid)

    async def cancelled_open(self, h, cid):
        error = "stopped" if cid in h.stopped_before_open else "cancelled"
        await self.plugin.result(cid, {"ok": False, "error": error, "outcome": "the command was stopped before navigation",
                                       "runs_on": "cloud", "cloud_tier": self.tier})

    async def _run_command(self, h, cmd, epoch):
        cid = cmd.get("id")
        task = cmd.get("task") or ""
        key = f"{cmd.get('bot_user_id')}/{task}"
        # a command forwarded while the takeover is finishing (the plugin reads cloud before this process does)
        end = now() + 25
        while (h.state == "moving" or (h.state == "committed" and h.busy.locked())) and now() < end:
            await asyncio.sleep(0.1)
        if h.state == "returning":
            # the site is going back: not acked, released at once (the plugin holds it and publishes it to the phone)
            st, _ = await self.plugin.release(cid, self.device_name, epoch)
            self.note("released", user=h.user, site=h.site, id=(cid or "")[:8], status=st, why="returning")
            return
        if h.state != "cloud" or epoch != h.epoch:
            if h.state == "idle" and not h.pages and epoch >= h.epoch:
                # the plugin forwards to this tier a site this process does not hold (a restart): back to the phone
                await self.orphan(h.user, h.site, epoch, h.device)
            self.note("command_refused", user=h.user, site=h.site, id=(cid or "")[:8], state=h.state, epoch=epoch, hold_epoch=h.epoch)
            return
        if cid in h.cancelled:
            h.cancelled.discard(cid)
            await self.plugin.result(cid, {"ok": False, "error": "cancelled", "outcome": "the bot cancelled it", "runs_on": "cloud", "cloud_tier": self.tier})
            return
        # A concurrent review might finish while the plugin acknowledges
        # this command, or before the command acquires the page lock.
        pending_review = h.pages.get(key, {}).get("review")
        st, r = await self.plugin.ack(cid, self.device_name, epoch)
        if st != 200:
            self.note("ack_refused", user=h.user, site=h.site, id=cid[:8], status=st, error=(r or {}).get("error"))
            return
        if cid in h.cancelled:
            await self.cancelled_open(h, cid)
            return
        if key not in h.pages and cmd.get("action") == "close" and self.end_lost(h, key):
            await self.plugin.result(cid, {"ok": True, "outcome": "the page had stopped responding and is closed",
                                           "runs_on": "cloud", "cloud_tier": self.tier})
            if not h.pages:
                asyncio.create_task(self.give_back(h, "task_end"))
            return
        if key in h.lost and key not in h.pages and cmd.get("action") not in ("open", "navigate"):
            await self.plugin.result(cid, {"ok": False, "error": "page_frozen",
                                           "outcome": "the page stopped responding; the browser was closed: open it again",
                                           "runs_on": "cloud", "cloud_tier": self.tier})
            return
        if key not in h.pages and cmd.get("action") == "close":
            # never a page opened only to be closed: the cloud holds no page of this task (its page may be on a phone)
            await self.plugin.result(cid, {"ok": False, "error": "no_browser", "outcome": "the cloud holds no page of this task",
                                           "runs_on": "cloud", "cloud_tier": self.tier})
            return
        if key not in h.pages:
            # a task of this site the cloud did not open yet (a new task, or one the phone had not synced)
            if self.over_cap(h.user, 1):
                await self.plugin.result(cid, {"ok": False, "error": "cloud_full", "outcome": "the cloud browser is full",
                                               "runs_on": "cloud", "cloud_tier": self.tier})
                return
            es = None
            h.transient_slots += 1
            try:
                sh = self.shadows.get((h.user, h.site))
                sp = (sh.pages.get(key) if sh else None) or {}
                _, measured = sh.recent_display() if sh else (None, None)
                viewport = sp.get("viewport") or measured or E.device_viewport((h.presentation or {}).get("screen"))
                es = await self.engine.open(None, viewport, self.page_events(h, key),
                                            site=h.site, profile=sp.get("deviceProfile") or h.presentation)
                bundle = sh.bundle() if sh and (sh.cookies or sh.origins or h.seeded or sh.last_writer) else (self.store.get("jar", h.user, h.site) or {"cookies": [], "origins": {}})
                args = cmd.get("args") or {}
                if isinstance(args, str):
                    args = json.loads(args)
                url = args.get("url") if isinstance(args, dict) else None
                origin = None
                if (cmd.get("action") in ("open", "navigate") and hasattr(es, "prime_origin")
                        and isinstance(url, str) and H.page_url_in_site(url, h.site)
                        and urlparse(url).username is None and urlparse(url).password is None):
                    origin = E.origin_of(url)
                shared, versions = {}, {}
                lost = await self.lost_login(h, key, bundle, origin)
                if lost:
                    cookies, storage, versions = lost
                else:
                    storage = {}
                    cookies = await self.cookies_for_new_page(h, key, bundle, origin=origin, shared=shared, versions=versions)
                installed = await es.set_cookies(cookies)
                if not isinstance(installed, dict) or installed.get("failed"):
                    raise RuntimeError("session cookies not accepted")
                if shared:
                    await self.prime_shared(es, origin, shared)
                for o, data in storage.items():
                    try:
                        # read while the page was writing: still its latest login
                        if hasattr(es, "prime_origin") and not await self.prime_shared(es, o, {**data, "storageIncomplete": False}) \
                                and any(data.get(k) for k in ("error", "idbSkipped", "nonExtractableKeys")):
                            versions.pop(o)   # it cannot be copied: the page starts without it, and is no newer login
                    except Exception:
                        if o == origin:
                            raise
                        versions.pop(o)       # another address of the site: its own storage waits for the give-back
                if lost and origin and origin not in versions:
                    # it froze before it was ever read: as a new task, from the site's saved login
                    await self.prime_fresh(es, h, {"bot": key.split("/", 1)[0], "url": url},
                                           h.jar or self.store.get("jar", h.user, h.site) or {}, cookies)
                if cid in h.cancelled:
                    await self.cancelled_open(h, cid)
                    return
                if any(h.origin_versions.get((cmd["bot_user_id"], o), {}).get("revision") != r for o, r in versions.items()):
                    raise RuntimeError("the active login changed while opening another tab")
                if h.state == "cloud" and h.epoch == epoch and key not in h.pages:
                    h.imported |= {H.cookie_wire_key(c) for c in cookies}
                    partitions = {H.cookie_key(c): c["partition"] for c in cookies if c.get("partition")}
                    h.pages[key] = {"es": es, "lock": asyncio.Lock(), "partitions": partitions, "fp": None,
                                    "last": now(), "origin_versions": versions,
                                    "ck_keys": {H.cookie_wire_key(c) for c in cookies}}
                    es = None     # owned by h.pages
            except Exception as e:
                if cid in h.cancelled:
                    await self.cancelled_open(h, cid)
                    return
                await self.plugin.result(cid, {"ok": False, "error": "unavailable", "outcome": f"the cloud page could not open: {type(e).__name__}",
                                               "runs_on": "cloud", "cloud_tier": self.tier})
                return
            finally:
                try:
                    if es is not None:  # lost the site, another command opened the page, or cancelled
                        await self.safe_close(es)
                finally:
                    h.transient_slots -= 1
        p = h.pages.get(key)
        if not p or h.state != "cloud" or h.epoch != epoch:
            if h.state == "returning":
                await self.plugin.release(cid, self.device_name, epoch)
            else:
                await self.plugin.result(cid, {"ok": False, "error": "no_browser", "outcome": "the cloud holds no page of this task"})
            return
        h.preparing.pop(cid, None)
        pending_review = pending_review or p.get("review")
        h.queued[cid] = key
        async with p["lock"]:
            if cid not in h.queued:
                return                                   # released by the give-back
            h.queued.pop(cid, None)
            if p.get("closing"):
                # the person stopped the task while this waited (the lock is FIFO: it would run on the stopped page)
                await self.plugin.result(cid, {"ok": False, "error": "stopped", "outcome": "the person stopped this task",
                                               "runs_on": "cloud", "cloud_tier": self.tier})
                return
            if h.state != "cloud" or h.epoch != epoch or h.pages.get(key) is not p:
                # the page went while this waited (give-back, Stop): the plugin re-targets it
                await self.plugin.release(cid, self.device_name, epoch)
                return
            if cid in h.cancelled:
                h.cancelled.discard(cid)
                res = {"ok": False, "error": "cancelled", "outcome": "the bot cancelled it"}
                t0 = now()
            elif cmd.get("action") != "close" and self.stale_tab(h, key, p):
                t0 = now()
                res = {"ok": False, "error": "session_changed",
                       "outcome": "The session changed in another tab. This tab can only be closed. "
                                  "Do not repeat the action. Ask before opening a fresh tab."}
            elif key in h.passkey:
                # the page asked for a passkey before this command (on its own, or after the last result went out)
                res, t0 = self.passkey_result(h, key), now()
            elif pending_review and cmd.get("action") not in ("snapshot", "close", "hand_over"):
                t0 = now()
                res = {"ok": False, "error": "return_review_required",
                       "outcome": "Nothing ran. Read this returned task with client_browser_snapshot before acting."}
            else:
                p["running"] = cid
                h.last_command = now()
                t0 = now()
                ev = self.eval_grant(h, key)
                if cmd.get("action") in ("page_text", "app_open", "widget_snapshot", "app_snapshot", "hub_snapshot"):
                    res = {"ok": False, "error": "unsupported", "outcome": f"{cmd.get('action')} runs on the person's phone, not in the cloud"}
                elif hasattr(p["es"], "exec_command"):
                    try:
                        timeout = max(5, cmd.get("deadline", 0) / 1000 - now())
                        if p.get("review") and cmd.get("action") == "snapshot":
                            res = await asyncio.wait_for(p["review"].snapshot(p["es"], cmd, ev, timeout), timeout)
                            if res.get("return_review") == "accepted" and not p.get("closing") and key not in h.passkey:
                                p.pop("review")
                                self.transfer_note(h.user, h.return_snapshot, "review", "accepted")
                        else:
                            res = await p["es"].exec_command(cmd, ev, timeout=timeout)
                    except Exception as e:
                        if p.get("review") and cmd.get("action") == "snapshot":
                            res = {"ok": False, "error": "return_unverified",
                                   "outcome": "The review could not finish. Tell the person in chat."}
                        else:
                            res = {"ok": False, "error": "action_failed", "outcome": f"the cloud executor failed: {type(e).__name__}"}
                else:
                    res = {"ok": False, "error": "unsupported", "outcome": "this cloud tier does not run bot commands yet"}
                if key not in h.passkey and cmd.get("action") not in ("snapshot", "status", "page_text", "close"):
                    await asyncio.sleep(0.2)             # a WebAuthn request the step caused may still be on its way
                if key in h.passkey:
                    res = self.passkey_result(h, key)
                if res.get("error") == "denied" and cmd.get("action") == "eval":
                    res["error"] = "needs_person"
                    res["outcome"] = "running this code needs the person's answer, and their phone is away: ask the person, or hand the page over"
                p["running"] = None
                p["last"] = h.last_command = now()
            res["runs_on"], res["cloud_tier"] = "cloud", self.tier
            # Only an explicit choice negotiated with the plugin keeps the page here.
            # Ordinary hand-overs, identity-provider pages and passkeys stay native.
            if (h.cloud_first and cmd.get("cloud_choice") is True and cmd.get("action") == "hand_over"
                    and res.get("ok") and res.get("handover_id") == cid and res.get("handover_kind") == "hand_over"
                    and H.page_url_in_site(res.get("url") or "", h.site)):
                res["cloud_choice"] = True
                res["outcome"] = "the person can confirm this choice on the phone; wait for their answer before acting"
            # A second step or an immediate service restart can follow the result. Take the snapshot
            # under the page lock first. An unresponsive page must not suppress a completed result.
            check_started = time.monotonic()
            frozen = res.get("error") == "page_frozen"
            if frozen and h.pages.get(key) is p:
                # The answer says the browser was closed: close it before the answer goes out, or the next open runs on
                # the same stuck page. Nothing can be read from it; its last checkpoint opens the next page signed in.
                await self.drop_frozen(h, key)
            try:
                if not frozen:
                    await asyncio.wait_for(self.checkpoint(h, key), 2)
            except Exception as e:
                self.transfer_note(h.user, h.return_snapshot, "checkpoint",
                                   "timeout" if isinstance(e, asyncio.TimeoutError) else "failed")
                self.note("checkpoint_error", user=h.user, site=h.site, error=type(e).__name__, epoch=h.epoch,
                          ms=int((time.monotonic() - check_started) * 1000))
        st, _ = await self.plugin.result(cid, res)
        self.note("command", user=h.user, site=h.site, action=cmd.get("action"), ok=res.get("ok"), error=res.get("error"),
                  ms=int((now() - t0) * 1000), delivered=st)
        if res.get("handover_id") and not res.get("cloud_choice"):
            # the bot needs the person: the page goes back to the phone, where the request card shows on open
            asyncio.create_task(self.give_back(h, "handover"))
        elif cmd.get("action") == "close" and res.get("ok"):
            await self.close_page(h, key, keep=True)
            self.end_lost(h, key)                        # reopened after a freeze, and never got to the site
            if not h.pages:
                asyncio.create_task(self.give_back(h, "task_end"))

    # ---- device → service

    def can_stage(self, user, size, replacing=None, superseding=None):
        """Reserve the whole frame up front. A partial upload cannot crowd out its own last chunk."""
        total = own = size
        for (u, _, _, _), active in self.uploads.items():
            total += active.total
            if u == user:
                own += active.total
        for (u, site), saved in self.returns.items():
            if (u, site) != replacing:
                n = sum(saved.sizes.values())
                total += n
                # A retry from the same device may supersede an abandoned
                # receipt. Count the old memory until the replacement seals.
                if u == user and saved is not superseding:
                    own += n
        return total <= RETURN_POOL_LIMIT and own <= RETURN_BATCH_LIMIT

    async def accept_part(self, user, device, socket, msg):
        site, key, seq = msg.get("site"), msg.get("page"), msg.get("seq")
        token, offset, total = msg.get("return_snapshot"), msg.get("offset"), msg.get("total")
        if (not isinstance(site, str) or not 1 <= len(site) <= 253 or not isinstance(key, str)
                or not 1 <= len(key) <= 180 or type(seq) is not int or seq <= 0
                or not isinstance(token, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{8,64}", token)):
            return None
        info = {"site": site, "page": key, "seq": seq, "return_snapshot": token}
        def refused(detail):
            self.transfer_note(user, token, "upload", return_reason(detail), total=total)
            return {**info, "t": "over_budget", "detail": detail}
        data = msg.get("chunk")
        if (type(total) is not int or not 0 < total <= RETURN_PAGE_LIMIT
                or type(offset) is not int or not 0 <= offset < total
                or not isinstance(data, str) or len(data) > 4 * ((RETURN_CHUNK + 2) // 3)):
            return refused("invalid upload size")
        try:
            part = base64.b64decode(data, validate=True)
        except ValueError:
            return refused("invalid upload part")
        if len(part) != min(RETURN_CHUNK, total - offset):
            return refused("invalid upload length")
        at = now()
        self.prune_returns(at)
        k = user, device, site, key
        batch = self.returns.get((user, site))
        if offset == 0:
            previous = self.uploads.get(k)
            if previous is not None and previous.socket is socket and previous.seq >= seq:
                return refused("duplicate upload")
            if previous is not None:
                self.uploads.pop(k)
                self.transfer_note(user, previous.token, "upload", "superseded", total=previous.total,
                                   received=len(previous.data))
            abandoned = batch if batch and batch.device == device and batch.token != token else None
            if (len(self.uploads) >= CAP_PER_SERVICE or sum(u == user for u, *_ in self.uploads) >= CAP_PER_PERSON
                    or not self.can_stage(user, total, superseding=abandoned)):
                return refused("return capacity")
            self.uploads[k] = ReturnUpload(socket, seq, token, total, at)
        upload = self.uploads.get(k)
        if (upload is None or upload.socket is not socket or upload.seq != seq or upload.token != token
                or upload.total != total or len(upload.data) != offset):
            return refused("upload out of order")
        upload.data.extend(part)
        if not offset or (offset * 4 // total != len(upload.data) * 4 // total and len(upload.data) < total):
            self.transfer_note(user, token, "upload", "progress", total=total, received=len(upload.data))
        upload.expires = at + RETURN_IDLE
        if batch and batch.token == token and batch.device == device:
            batch.touch(at)
        if len(upload.data) < total:
            return {**info, "t": "synced_part", "received": len(upload.data)}
        try:
            # Decoding a multi-megabyte state must not block other browser sockets.
            frame = await asyncio.to_thread(json.loads, upload.data)
        except (ValueError, RecursionError):
            return refused("invalid return")
        finally:
            current = self.uploads.get(k) is upload
            if current:
                self.uploads.pop(k)
        if (not current or socket.closed or not isinstance(frame, dict) or frame.get("t") != "sync"
                or frame.get("site") != site or frame.get("page") != key or frame.get("seq") != seq
                or frame.get("full") is not True or not isinstance(frame.get("d"), dict)
                or frame["d"].get("returnSnapshot") != token):
            return refused("return mismatch")
        return self.accept_sync(user, device, frame, uploaded=True)

    def discard_uploads(self, socket):
        for key, upload in list(self.uploads.items()):
            if upload.socket is socket:
                self.uploads.pop(key)
                self.transfer_note(key[0], upload.token, "upload", "socket_closed", total=upload.total,
                                   received=len(upload.data))

    def accept_sync(self, user, device, msg, *, uploaded=False):
        """Apply one socket frame. A refusal must neither advance seq nor acknowledge stale storage."""
        site, key, seq = msg.get("site"), msg.get("page"), msg.get("seq")
        info = {"site": site, "page": key, "seq": seq}
        def refused(detail):
            body = msg.get("d")
            if isinstance(body, dict):
                self.transfer_note(user, body.get("returnSnapshot"), "seal", return_reason(detail))
            return {**info, "t": "over_budget", "detail": detail}
        if (not isinstance(site, str) or not 1 <= len(site) <= 253 or not isinstance(key, str)
                or not 1 <= len(key) <= 180 or type(seq) is not int or seq <= 0):
            return None
        sh = self.shadow(user, site)
        pg = sh.pages.get(key) or {}
        full, data = msg.get("full") is True, msg.get("d")
        if not full and (msg.get("base") != pg.get("seq") or pg.get("source_device") != device):
            return {**info, "t": "need_full"}
        if not isinstance(data, dict):
            return None
        origins = data.get("origins") or {}
        if not isinstance(origins, dict):
            return refused("invalid origin")
        # A legacy sync may include other origins. Keep the existing filter
        # before accounting; do not reject the page for a foreign iframe.
        origins = {o: v for o, v in origins.items() if H.origin_in_site(o, site)}
        data = {**data, "origins": origins}
        token = data.get("returnSnapshot")
        t = now()
        if token is not None:
            # A protected return is a fresh, complete snapshot of this page, not
            # a reference to whatever the most recent background sync wrote.
            if (not full or data.get("storageIncomplete") or not isinstance(token, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{8,64}", token)
                    or not isinstance(data.get("url"), str) or not H.page_url_in_site(data["url"], site)
                    or not isinstance(data.get("phoneSignature"), dict) or not data["phoneSignature"]
                    or len(origins) != 1 or not isinstance(data.get("cookies_up", []), list)):
                return refused("incomplete return")
            state = data.get("pageState")
            if state is not None and (not isinstance(state, dict) or state.get("url", data["url"]) != data["url"]):
                return refused("page changed")
            origin, values = next(iter(origins.items()))
            u = urlparse(data["url"])
            if (not isinstance(values, dict) or not H.origin_in_site(origin, site)
                    or urlparse(origin).netloc.lower() != u.netloc.lower() or urlparse(origin).scheme != u.scheme
                    or values.get("idbSkipped") or values.get("nonExtractableKeys")
                    or not isinstance(values.get("localStorage_full"), dict)
                    or not isinstance(values.get("sessionStorage_full"), dict)
                    or not isinstance(values.get("indexedDB"), list) or not isinstance(values.get("cacheStorage"), list)):
                return refused("incomplete return")
        # Work on an isolated candidate. Large values (IDB, Cache Storage) are
        # immutable after parsing. Only the small maps changed by merge are copied.
        target = sh.candidate(key, origins)
        cost = compact_size(origins) if origins else 0
        lane = "return" if token else "initial" if full and cost > BUDGET_PER_MIN else "warm"
        if cost > BUDGET_TOTAL and not (token and uploaded):
            return refused("origin exceeds 2 MiB")
        if token and compact_size(data) > RETURN_PAGE_LIMIT:
            return refused("return page too large")
        target.merge(key, data, full, cost, lane=lane)
        if target.over_budget:
            detail = next(iter(target.over_budget.values()))
            return refused(detail)
        target.pages[key].update(seq=seq, source_device=device, synced_at=t)
        target.last_writer = device
        if token:
            batch = self.returns.get((user, site))
            if batch is None or batch.token != token or batch.device != device or t >= batch.expires:
                self.prune_returns(t)
                if (user, site) not in self.returns and (
                        len(self.returns) >= CAP_PER_SERVICE or
                        sum(u == user for u, _ in self.returns) >= CAP_PER_PERSON):
                    return refused("return capacity")
                batch = ReturnBatch(device, token, t)
            if key not in batch.data:
                self.prune_returns(t)
                required = sum(batch.sizes.values()) + compact_size(data)
                if not self.can_stage(user, required, replacing=(user, site)):
                    return refused("return capacity")
            if not batch.add(key, data):
                return refused("return batch too large")
            batch.touch(t)
            self.returns[(user, site)] = batch
            # Transfer diagnostics are counts only. No raw session values,
            # browser task IDs, page URLs or receipt tokens leave the worker.
            self.note("return_synced", user=user, attempt=transfer_tag(token), origin_bytes=cost, tabs=len(batch.data))
            info["return_snapshot"] = token
        # A background full snapshot can supersede an encrypted login even
        # if the site uses no cookies. An incomplete or different writer
        # invalidates the old source without granting its data to a new bot.
        self.invalidate_saved_origin(user, site, set(origins).difference(sh.phone_writers))
        for o, od in origins.items():
            bot = key.split("/", 1)[0] if "/" in key else ""
            if full:
                complete = (not token and E.origin_of(data.get("url") or "") == o
                            and isinstance(od.get("localStorage_full"), dict)
                            and isinstance(od.get("indexedDB"), list) and isinstance(od.get("cacheStorage"), list)
                            and not data.get("storageIncomplete") and not od.get("idbSkipped")
                            and not od.get("nonExtractableKeys"))
                target.phone_writers[o] = (bot, device, tuple(target.cookies.values())) if complete and bot else None
            else:
                binding = target.phone_writers.get(o)
                if not binding or binding[:2] != (bot, device):
                    target.phone_writers[o] = None
        # Cookie-only updates, including writes from a different host of
        # this site, can invalidate data even when its origin is absent.
        current = self.site_cookie_values(target.cookies.values(), site)
        for o, binding in target.phone_writers.items():
            if binding and (binding[1] != device or self.site_cookie_values(binding[2], site) != current):
                target.phone_writers[o] = None
        if not token:
            self.shadows[(user, site)] = target
        else:
            # No partial batch (small or large) may publish credentials
            # into an unrelated cloud-first start. Keep a sequence marker
            # without a source device so the next warm edit needs a full base.
            sh.pages[key] = {"seq": seq}
            sh.phone_writers.update({o: None for o in origins})
        return {**info, "t": "synced"}

    def prune_returns(self, t):
        for k, upload in list(self.uploads.items()):
            if t >= upload.expires:
                self.uploads.pop(k, None)
                self.transfer_note(k[0], upload.token, "upload", "idle_timeout", total=upload.total, received=len(upload.data))
        for k, batch in list(self.returns.items()):
            if t >= batch.expires:
                self.returns.pop(k, None)
                self.transfer_note(k[0], batch.token, "commit", "expired")

    @staticmethod
    def compatible_cookies(pages, site, required=None):
        """One shared jar per site. Compare canonical keys across all
        origins before merging. Distinct host-only cookies are independent.
        On first load new preferences can appear, but imported credentials
        must agree wherever their domain and path apply.
        """
        by_key, views = {}, []
        for url, cookies in pages:
            seen = set()
            address = urlparse(url)
            for cookie in cookies:
                if not H.unexpired(cookie) or not H.in_site(cookie, site):
                    continue
                key = H.cookie_wire_key(cookie)
                if cookie.get("key") and cookie["key"] != key:
                    return False
                host_only = cookie.get("hostOnly", not cookie["domain"].startswith("."))
                identity = (cookie.get("value"), host_only, cookie.get("secure", False),
                            cookie.get("httpOnly", False), cookie.get("partition"))
                if key in by_key and by_key[key][0] != identity:
                    return False
                by_key[key] = (identity, cookie)
                seen.add(key)
            views.append((address, seen))
        for key, (identity, cookie) in by_key.items():
            if required is not None and key not in required:
                continue
            domain = cookie["domain"].lstrip(".").lower()
            path = cookie.get("path") or "/"
            for address, seen in views:
                host, request_path = address.hostname or "", address.path or "/"
                applies = host == domain if identity[1] else H.host_matches(domain, host)
                if (applies and (not identity[2] or address.scheme == "https") and
                        (request_path == path or request_path.startswith(path.rstrip("/") + "/")) and key not in seen):
                    return False
        return True

    def returned_shadow(self, h, tasks):
        batch = self.returns.get((h.user, h.site))
        if (not batch or batch.token != h.return_snapshot or batch.device != h.device
                or now() >= batch.expires):
            return None
        keys = [f"{task['bot']}/{task['task']}" for task in tasks]
        if not keys or len(set(keys)) != len(keys) or set(keys) != set(batch.data):
            return None
        # Consume this exact attempt. Ordinary writes, a later reconnect or
        # another device cannot replace data between the ack and the takeover.
        self.returns.pop((h.user, h.site), None)
        if not self.compatible_cookies([(d["url"], d.get("cookies_up", [])) for d in batch.data.values()], h.site):
            return None
        staged = Shadow(h.user, h.site)
        shared = {}
        for key in keys:
            data = batch.data[key]
            for origin, value in data["origins"].items():
                # One device, one origin, one account. Never overwrite an
                # earlier tab's identity with a different login mid-batch.
                state = (value.get("localStorage_full"), value.get("indexedDB"),
                         self.site_cookie_values(data.get("cookies_up", []), h.site))
                if origin in shared and shared[origin] != state:
                    return None
                shared[origin] = state
            staged.merge(key, data, False, 0, lane="return")
        return staged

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
                if not isinstance(msg, dict):
                    continue
                d.last_hb = now()
                t = msg.get("t")
                if t == "hb":
                    d.state = msg.get("state") or "active"
                    continue
                if t not in ("sync", "sync_part"):
                    continue
                if d.ws is not ws:
                    break
                try:
                    if t == "sync_part":
                        reply = await self.accept_part(user, device, ws, msg)
                    else:
                        reply = self.accept_sync(user, device, msg)
                except (TypeError, ValueError, KeyError, AttributeError, RecursionError):
                    reply = None
                if reply:
                    await ws.send_str(json.dumps(reply))
        finally:
            self.discard_uploads(ws)
            if d.ws is ws:
                d.ws, d.closed_at = None, now()
        return ws

    async def h_seed(self, req):
        """POST /v1/seed/{site} (the device's ticket; cloud-first): the site's cookies from the phone's agent store, for a
        start the plugin committed. The first seed of the hold's epoch counts. Merged into the shadow under the jar rule
        (docs/relay-cloud-first.md): when the phone applied the jar's generation (or a later one) its cookies win, else
        the jar's do (a refresh token the cloud rotated is never replaced by the phone's spent one)."""
        user, device = self.auth.ticket(req)
        site = req.match_info["site"]
        try:
            b = await req.json()
        except Exception:
            raise web.HTTPBadRequest(text="json")
        if not isinstance(b, dict):
            raise web.HTTPBadRequest(text="seed")
        status, answer = self.apply_seed(user, site, {**b, "_device": device})
        return web.json_response(answer, status=status)

    def apply_seed(self, user, site, b):
        """The seed's merge (h_seed): (status, answer)."""
        h = self.holds.get((user, site))
        epoch = int(b.get("epoch") or 0)
        if (not h or h.state in ("idle", "phone") or epoch > h.epoch) and epoch > 0:
            # the device heard of the start before the plugin's /v1/committed reached this tier: kept for that epoch
            # and merged when the commit arrives (review 2, #9)
            self.early_seeds[(user, site)] = (epoch, b, now())
            return 202, {"ok": True, "buffered": True}
        if not h or h.state != "committed" or epoch != h.epoch:
            return 409, {"ok": False, "error": "not_waiting", "state": h.state if h else None}
        if h.seeded:
            return 200, {"ok": True, "kept": "first"}
        phone = {}
        for c in b.get("cookies") or []:
            if isinstance(c, dict) and c.get("name") and c.get("domain") and H.in_site(c, site):
                c = {k: v for k, v in c.items() if k != "key"}
                phone[H.cookie_wire_key(c)] = c
        sh = self.shadows.get((user, site))
        jar = self.store.get("jar", user, site) or {}
        h.seed_device = b.get("_device")
        previous = sh.cookies.values() if sh and (sh.cookies or sh.last_writer) else jar.get("cookies") or []
        cloud = {H.cookie_wire_key(c): c for c in previous if H.in_site(c, site) and H.unexpired(c)}
        phone = {k: c for k, c in phone.items() if H.unexpired(c)}
        # a jar written before generations: its time stands for one (the phone's spent tokens never win over it)
        jar_gen = int(jar.get("gen") or int(float(jar.get("t") or 0) * 1000))
        phone_newer = int(b.get("applied_gen") or 0) >= jar_gen
        # A phone that already applied this generation may have signed out
        # or switched accounts. Never mix older site storage into that seed.
        h.storage_changed = phone_newer and self.site_cookie_values(phone.values(), site) != self.site_cookie_values(cloud.values(), site)
        # A device that applied the latest generation is authoritative
        # even when every cookie is gone. An older device cannot replay a
        # deleted credential over a newer cloud generation.
        authoritative = jar_gen > 0 and phone_newer and isinstance(b.get("cookies"), list)
        deleted = set(jar.get("deleted_keys") or [])
        merged = {} if authoritative else dict(cloud)
        for k, c in phone.items():
            if phone_newer or (k not in merged and k not in deleted):
                merged[k] = c
        sh = self.shadow(user, site)
        sh.cookies = merged
        disk = {H.cookie_wire_key(c): c for c in jar.get("cookies", []) if H.in_site(c, site) and H.unexpired(c)}
        disk_changed = self.site_cookie_values(disk.values(), site) != self.site_cookie_values(phone.values(), site)
        if authoritative and h.storage_changed:
            sh.origins.clear()
            sh.tab_storage.clear()
            sh.phone_writers.clear()
            sh.pages.clear()
        if authoritative and (h.storage_changed or disk_changed):
            deleted.update((set(disk) | set(cloud)) - set(phone))
            deleted.difference_update(phone)
            jar = {"cookies": list(merged.values()), "origins": {}, "t": now(),
                   "gen": jar_gen, "deleted_keys": sorted(deleted)}
            self.store.put("jar", user, site, jar)
        if not sh.origins and jar.get("origins"):
            sh.origins = {o: d for o, d in jar["origins"].items() if H.origin_in_site(o, site) and d and not d.get("error")}
        sh.last_sync = now()
        h.presentation = E.start_profile(b.get("deviceProfile"))
        sh.remember_display(h.presentation)
        h.seeded = True
        self.note("seeded", user=user, site=site, phone=len(phone), cloud=len(cloud), merged=len(merged), phone_newer=phone_newer,
                  display_settings=h.presentation is not None,
                  waited_ms=int((now() - getattr(h, "seed_from", now())) * 1000))
        return 200, {"ok": True, "cookies": len(merged)}

    async def h_mailbox(self, req):
        user, device = self.auth.ticket(req)
        site = req.match_info["site"]
        m = self.store.get("mail", user, site)
        if req.method == "GET":
            if m is None:
                raise web.HTTPNotFound()
            payload = await asyncio.to_thread(mailbox_bytes, m)
            return web.Response(body=payload, content_type="application/json", charset="utf-8")
        try:
            b = await req.json() if req.can_read_body else {}
        except Exception:
            b = {}
        if m is not None and b.get("epoch") is not None and int(b.get("epoch") or 0) == int(m.get("epoch") or 0):
            # only the ack of this bundle's epoch deletes it (an older take-back's ack leaves a newer bundle)
            self.store.drop_indexed("mail", user, site)
            return web.json_response({"ok": True})
        return web.json_response({"ok": m is None, "kept": m is not None, "epoch": (m or {}).get("epoch")},
                                 status=200 if m is None else 409)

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
                                  "holds": len(self.holds), "occupied": self.occupied(), "capacity": CAP_PER_SERVICE})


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
    r.add_post("/v1/seed/{site}", cloud.h_seed)
    web.run_app(app, host=args.host, port=args.port, print=None, access_log=None)


if __name__ == "__main__":
    main()
