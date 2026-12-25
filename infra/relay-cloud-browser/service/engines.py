"""Cloud browser engines behind one interface, for the hand-off server (cloud_server.py).

  chromium  Playwright Chromium headless (client hints off, the lab's certificate trusted by its SPKI pin)
  webkit    Playwright WebKit headless
  macwk     the Mac's own WKWebView, through the macwk_engine helper (JSON lines; server/macwk/)

Every engine runs the shared page-side library (shared/transfer.js) for storage and page state, and the observer
(shared/observer.js) at document start. Cookie values pass through here but are never logged.
"""
import asyncio
import base64
import json
import shutil
import tempfile
import os
import time
from pathlib import Path
from urllib.parse import urljoin, urlparse

import netpolicy as NP

ROOT = Path(__file__).resolve().parent.parent
TRANSFER_JS = (ROOT / "js/transfer.js").read_text()
OBSERVER_JS = (ROOT / "js/observer.js").read_text()
SPKI = Path(os.environ.get("RELAY_CLOUD_LAB_SPKI", str(Path.home() / "relay-builds/cloud-handoff/lab-tls/spki.txt")))
LAB_SUFFIXES = (".127.0.0.1.sslip.io", ".127.0.0.1.nip.io", ".localtest.me")
CLOUD_PRELUDE = "globalThis.__relayCloud = true;"
# WPE's media engine (GStreamer 1.22 and 1.26) can deadlock the page's main thread when a playing video seeks, and every
# round of a looped video is a seek: a page of animated stickers froze within minutes. Nobody watches a silent loop
# here, so it plays once and keeps its last frame.
PLAY_LOOPS_ONCE = """addEventListener("play", (e) => { const v = e.target; if (v && v.loop && v.muted) v.loop = false; }, true);"""
# Scope (2026-12-05, kept 2026-12-21): the cloud engine is honest about what it is. No automation-flag hiding, no
# posing as the phone's hardware: no navigator/WebGL/canvas/audio/plugins/worker patches, no UA-CH metadata. When the
# phone reports its page's device profile, the context takes only ordinary device emulation from it (device_context):
# the User-Agent string, locale, timezone, viewport/screen, device scale factor, mobile and touch. Sites that detect or
# refuse the cloud get the page back on the phone (the signed-in check).


def origin_of(url):
    u = urlparse(url)
    return f"{u.scheme}://{u.netloc}"


def lab_host(host):
    return any((host or "").endswith(s) for s in LAB_SUFFIXES)


def body_fn(code, args):
    """An async arrow taking one object whose keys become local names (what callAsyncJavaScript does natively)."""
    names = "".join(f"const {k} = __a[{json.dumps(k)}];" for k in (args or {}))
    return f"async (__a) => {{ {names} {code} }}"


def to_pw_cookie(c, engine):
    d = {"name": c["name"], "value": c["value"], "path": c.get("path") or "/",
         "httpOnly": bool(c.get("httpOnly")), "secure": bool(c.get("secure"))}
    dom = c["domain"]
    d["domain"] = dom                                     # leading dot = domain cookie; none = host-only
    if not c.get("session") and c.get("expires"):
        d["expires"] = float(c["expires"])
    ss = (c.get("sameSite") or "").lower()
    if not ss:
        # The phone cannot tell SameSite=None from an unset attribute (HTTPCookie.sameSitePolicy is nil for both).
        # WebKit sends an unset cookie cross-site; Chromium would treat it as Lax. A Secure one becomes None so it
        # behaves as on the phone; a non-Secure one cannot be None in Chromium and stays unset.
        ss = "none" if d["secure"] else ""
    if ss == "none" and not d["secure"]:
        ss = ""
    if ss in ("lax", "strict", "none"):
        d["sameSite"] = ss.capitalize()
    if c.get("partition") and engine == "chromium":
        d["partitionKey"] = c["partition"]          # CHIPS: the top-level site
    return d


def from_pw_cookie(c):
    out = {"name": c["name"], "value": c["value"], "domain": c["domain"], "path": c.get("path") or "/",
           "secure": bool(c.get("secure")), "httpOnly": bool(c.get("httpOnly")),
           "session": c.get("expires", -1) in (-1, None), "hostOnly": not c["domain"].startswith(".")}
    if not out["session"]:
        out["expires"] = float(c["expires"])
    if c.get("sameSite") in ("Lax", "Strict", "None"):
        out["sameSite"] = c["sameSite"].lower()
    if c.get("partitionKey"):
        out["partition"] = c["partitionKey"]
    return out


class EngineSession:
    """One browsing context of one engine."""
    kind = "?"

    async def eval(self, code, args=None, page=None): ...
    async def goto(self, url, timeout=25): ...
    async def cookies(self): ...
    async def set_cookies(self, cookies): ...
    async def delete_cookies(self, cookies): ...
    async def seed_origin(self, origin, data, replace=False): ...
    async def snapshot(self, scale, quality): ...
    async def input(self, ev): ...
    async def url(self): ...
    async def history(self): ...
    async def close(self): ...

    async def dump(self, opts=None):
        return await self.eval(TRANSFER_JS + "\nreturn await __relayT.dump(opts);", {"opts": opts or {}})

    async def restore_state(self, ps):
        return await self.eval(TRANSFER_JS + "\nreturn await __relayT.restoreState(ps);", {"ps": ps})

    async def signature(self):
        return await self.eval(TRANSFER_JS + "\nreturn __relayT.pageSignature();", {})


# ------------------------------------------------------------------------------------------------ Playwright

CLOSE_TIMEOUT_S = 10


def profile_processes(profile):
    """The browser started for this profile and the processes it started. Every session has its own."""
    import psutil
    found = {}
    for proc in psutil.process_iter():
        try:
            if any(str(profile) in arg for arg in proc.cmdline()):
                for one in [proc, *proc.children(recursive=True)]:
                    found[one.pid] = one
        except psutil.Error:
            pass
    return list(found.values())


def kill_processes(procs):
    import psutil
    left = 0
    for proc in procs:
        try:
            proc.kill()                                  # psutil checks the start time: never a reused pid
            left += 1
        except psutil.Error:
            pass
    if left:
        time.sleep(0.3)                                  # let them go before their profile folder is removed


def profiles_dir():
    return Path(os.environ.get("CH_PROFILES") or tempfile.gettempdir())


def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False
    except (PermissionError, ValueError, OSError):
        return True


def clean_stale_profiles():
    """Persistent WebKit profiles a crashed or killed service left (ch-wk-*): those of a process that is gone, or
    without an owner and older than six hours. Another live service's profiles are left alone."""
    removed = 0
    for d in profiles_dir().glob("ch-wk-*"):
        try:
            owner = (d / ".relay-owner").read_text().strip()
            stale = not pid_alive(owner)
        except FileNotFoundError:
            stale = time.time() - d.stat().st_mtime > 6 * 3600
        except Exception:
            continue
        if stale:
            shutil.rmtree(d, ignore_errors=True)
            removed += 1
    return removed


def known_timezone(tz):
    """An IANA timezone this machine knows (an unknown one makes the engine refuse the page, not just the zone)."""
    try:
        import zoneinfo
        zoneinfo.ZoneInfo(tz)
        return True
    except Exception:
        return False


def languages_for(profile):
    """Preferred content languages, validated before they are used for HTTP negotiation."""
    langs = profile.get("languages")
    if not isinstance(langs, list) or not langs:
        langs = [profile.get("language")]
    out = []
    for lang in langs[:4]:
        if (isinstance(lang, str) and lang.isascii() and 1 < len(lang) <= 35
                and all(part.isalnum() and len(part) <= 8 for part in lang.split("-")) and lang not in out):
            out.append(lang)
    return out


def accept_language(languages):
    preferred = list(languages)
    for lang in languages:
        base = lang.split("-")[0]
        if base not in preferred:
            preferred.append(base)
    return ",".join(lang if i == 0 else f"{lang};q={1 - i / 10:.1f}" for i, lang in enumerate(preferred))


def device_context(profile):
    """Playwright context options from the device profile the phone reported for its page (Android:
    cloud-profile.js), only ordinary device emulation: user_agent, locale, timezone_id, screen, device_scale_factor.
    {} without a usable profile (Playwright's own defaults then). Nothing else of the phone is copied."""
    if not isinstance(profile, dict):
        return {}
    kw = {}
    ua = profile.get("ua")
    if isinstance(ua, str) and 0 < len(ua) < 400 and ua.isprintable():
        kw["user_agent"] = ua
    langs = languages_for(profile)
    if langs:
        kw["locale"] = langs[0]
    tz = profile.get("tz")
    if isinstance(tz, str) and 0 < len(tz) < 64 and all(c.isalnum() or c in "/_+-" for c in tz) and known_timezone(tz):
        kw["timezone_id"] = tz
    scr = profile.get("screen")
    if isinstance(scr, dict):
        w, h = scr.get("width"), scr.get("height")
        if all(isinstance(v, (int, float)) and 100 <= v <= 8000 for v in (w, h)):
            kw["screen"] = {"width": int(w), "height": int(h)}
    dpr = profile.get("dpr")
    if type(dpr) in (int, float) and 0.5 <= dpr <= 5:
        kw["device_scale_factor"] = float(dpr)
    return kw


def start_profile(raw):
    """Only keep validated display options for this hold. Older clients seed just their cookies."""
    fields = device_context(raw)
    if not fields.get("user_agent"):
        return None
    profile = {"ua": fields["user_agent"]}
    if "locale" in fields:
        profile["languages"] = languages_for(raw)
    for option, field in (("timezone_id", "tz"), ("screen", "screen"), ("device_scale_factor", "dpr")):
        if option in fields:
            profile[field] = fields[option]
    return profile


def device_viewport(viewport):
    """A hidden or detaching view may momentarily report zero size. Its page is still usable."""
    if isinstance(viewport, dict) and all(type(viewport.get(k)) in (int, float) and 1 <= viewport[k] <= 8000
                                          for k in ("width", "height")):
        return {k: int(viewport[k]) for k in ("width", "height")}
    return {"width": 402, "height": 874}


async def replace_bootstrap(page, url, *, wait_until, timeout):
    """Replace a newly created blank or our own storage document. Never retry a link on timeout."""
    async with page.expect_navigation(wait_until=wait_until, timeout=timeout) as pending:
        await page.evaluate("dest => { location.replace(dest); }", url)
    return await pending.value


class PlaywrightEngine:
    def __init__(self, pw, kind):
        self.pw, self.kind, self.browser = pw, kind, None
        self.on_exit = None
        self.egress = None

    async def start(self):
        t = time.time()
        self.cleaned = clean_stale_profiles()
        # every connection of a cloud page goes through the egress proxy (netpolicy.py): the hops of a redirect chain
        # the browser follows itself are checked there, on the address actually connected to
        self.egress = await NP.EgressProxy().start()
        proxy = {"server": self.egress.url}
        if self.kind == "chromium":
            args = []
            if SPKI.exists():                         # trust the local lab's own certificate (lab hosts only)
                args.append("--ignore-certificate-errors-spki-list=" + SPKI.read_text().strip())
            # the full browser in new headless mode, not the stripped headless shell: the shell loses seeded Cache Storage
            # (functional; its User-Agent still says HeadlessChrome)
            # (<-loopback>: loopback addresses go through the proxy too, where they are refused)
            args.append("--proxy-bypass-list=<-loopback>")
            self.browser = await self.pw.chromium.launch(args=args, channel="chromium", proxy=proxy)
        else:
            self.browser = await self.pw.webkit.launch(proxy=proxy)
        self.start_ms = int((time.time() - t) * 1000)
        return self

    @staticmethod
    async def _with_device_retry(make, kw):
        """A context from kw; when the phone's locale or timezone is one this engine does not know (its ICU), again
        without them, so a device profile never costs the hand-off."""
        try:
            return await make(kw)
        except Exception:
            if "timezone_id" not in kw and "locale" not in kw:
                raise
            return await make({k: v for k, v in kw.items() if k not in ("timezone_id", "locale")})

    async def open(self, ua, viewport, notify, site=None, profile=None):
        dev = device_context(profile)
        kw = {"viewport": device_viewport(viewport),
              "device_scale_factor": dev.get("device_scale_factor", 2), "has_touch": True,
              # a service worker's requests would not pass the request guard: none run in a cloud page
              "service_workers": "block"}
        for k in ("locale", "timezone_id", "screen"):
            if k in dev:
                kw[k] = dev[k]
        if "locale" in dev:
            kw["extra_http_headers"] = {"Accept-Language": accept_language(languages_for(profile))}
        # A certificate WebKit cannot verify is accepted only in a session of a configured lab site (WebKit has no
        # SPKI pin switch, and the switch is per context, so it covers that session's other hosts too: the lab's pages
        # load their SDKs from public CDNs, which must keep working). Production has no lab hosts.
        lab_tls = self.kind != "chromium" and bool(site) and NP.tls_errors_allowed(site)
        if self.kind == "chromium":
            kw["is_mobile"] = True
        elif lab_tls:
            kw["ignore_https_errors"] = True
        if ua or dev.get("user_agent"):
            kw["user_agent"] = ua or dev["user_agent"]
        profile = None
        if self.kind == "webkit":
            # WebKit's ephemeral contexts drop Cache Storage records on the next navigation (the cache name survives, its
            # entries do not; measured on Linux WPE and macOS): a persistent profile per session, deleted on close
            profile = tempfile.mkdtemp(prefix="ch-wk-", dir=os.environ.get("CH_PROFILES") or None)
            (Path(profile) / ".relay-owner").write_text(str(os.getpid()))
            try:
                ctx = await self._with_device_retry(
                    lambda k: self.pw.webkit.launch_persistent_context(profile, proxy={"server": self.egress.url}, **k), kw)
            except Exception:
                shutil.rmtree(profile, ignore_errors=True)
                raise
        else:
            ctx = await self._with_device_retry(lambda k: self.browser.new_context(**k), kw)
        s = PWSession(self, ctx, notify)
        s.profile = profile

        def refuse(why):
            s.blocked.append(why)
            del s.blocked[:-20]

        async def guard(route):
            # Every request of the session (pages, frames, popups, subresources): http(s) to public hosts only, or a
            # configured lab host (netpolicy.py). The browser's request is passed on with route.continue_(), not replayed
            # through route.fetch(): a replayed request loses Sec-Fetch-* / Priority and gets Playwright's own
            # Accept-Encoding, so sites see a request no browser sends. Playwright calls this only for the first URL of
            # a redirect chain: the hops the browser follows go through the engine's egress proxy (refused there on a
            # non-public address) and are noted in on_response.
            req = route.request
            url = req.url
            ok, why = await NP.check_url(url)
            if not ok:
                refuse(why)
                await route.abort("blockedbyclient")
                return
            try:
                await route.continue_()
            except Exception:
                pass                                    # the page or request went away meanwhile

        async def check_redirect(nxt):
            ok, why = await NP.check_url(nxt)
            if not ok:
                refuse(f"a redirect to {why}")

        def on_response(resp):
            try:
                if 300 <= resp.status < 400 and resp.headers.get("location"):
                    asyncio.get_running_loop().create_task(check_redirect(urljoin(resp.url, resp.headers["location"])))
            except Exception:
                pass

        async def guard_ws(ws):
            ok, _ = await NP.check_url("http" + ws.url[2:] if ws.url.startswith("ws") else ws.url)
            if ok:
                ws.connect_to_server()
            else:
                await ws.close()

        try:
            await ctx.route("**/*", guard)
            ctx.on("response", on_response)
            if hasattr(ctx, "route_web_socket"):
                await ctx.route_web_socket("**/*", guard_ws)
            await ctx.expose_binding("__relayNotifyBinding", lambda src, body: notify({"page": 0, "body": body}))
            await ctx.add_init_script(CLOUD_PRELUDE + "globalThis.__relayNotify = (x) => globalThis.__relayNotifyBinding(x);")
            await ctx.add_init_script(OBSERVER_JS)
            if self.kind == "webkit":
                await ctx.add_init_script(PLAY_LOOPS_ONCE)
            # a persistent context opens with its first page (closing it would end the browser): use that one
            s.page = ctx.pages[0] if (profile and ctx.pages) else await ctx.new_page()
        except Exception:
            await s.close()                              # never leak a context (or its profile) that did not open
            raise
        s.pages.append(s.page)
        s.watch(s.page)
        ctx.on("page", s.on_popup)
        return s


class PWSession(EngineSession):
    def __init__(self, engine, ctx, notify):
        self.engine, self.ctx, self.notify = engine, ctx, notify
        self.kind = engine.kind
        self.pages, self.page, self.cdp = [], None, None
        self.visited = []
        self.bootstrap_url = None
        self.blocked = []           # why requests were refused (netpolicy), the last 20

    def watch(self, p):
        p.on("framenavigated", lambda fr: fr == p.main_frame and self._nav(p, fr.url))

    def _nav(self, p, url):
        if url.startswith("http"):
            self.visited.append(url)
            del self.visited[:-50]
        self.notify({"event": "nav", "url": url, "page": self.pages.index(p) if p in self.pages else -1})

    def on_popup(self, p):
        if p in self.pages:
            return
        self.pages.append(p)
        self.watch(p)
        p.on("close", lambda: self.pages.remove(p) if p in self.pages else None)
        self.notify({"event": "popup", "url": p.url})

    @property
    def top(self):
        return self.pages[-1] if self.pages else self.page

    async def eval(self, code, args=None, page=None):
        p = self.top if page is None else page
        return await p.evaluate(body_fn(code, args or {}), args or {})

    async def goto(self, url, timeout=25):
        t = time.time()
        status = None
        ok, why = await NP.check_url(url)
        if not ok:
            return {"url": self.page.url, "status": f"blocked: {why}", "blocked": why, "ms": 0}
        try:
            if self.page.url == self.bootstrap_url or (self.page.url == "about:blank" and not self.visited):
                self.bootstrap_url = None
                r = await replace_bootstrap(self.page, url, wait_until="load", timeout=timeout * 1000)
            else:
                r = await self.page.goto(url, wait_until="load", timeout=timeout * 1000)
            status = r.status if r else None
        except Exception as e:
            status = f"error {type(e).__name__}"
        return {"url": self.page.url, "status": status, "ms": int((time.time() - t) * 1000)}

    async def cookies(self):
        return [from_pw_cookie(c) for c in await self.ctx.cookies()]

    async def set_cookies(self, cookies):
        """One at a time with read-back, so one cookie the engine rejects cannot take the others with it."""
        ok, failed = [], []
        for c in cookies:
            try:
                await self.ctx.add_cookies([to_pw_cookie(c, self.kind)])
                ok.append(c)
            except Exception as e:
                failed.append({"name": c["name"], "domain": c["domain"], "why": type(e).__name__})
        have = {(c["name"], c["domain"].lstrip("."), c.get("path") or "/") for c in await self.cookies()}
        dropped = [{"name": c["name"], "domain": c["domain"], "why": "not in the jar after import (evicted or rejected)"}
                   for c in ok if (c["name"], c["domain"].lstrip("."), c.get("path") or "/") not in have]
        return {"set": len(ok) - len(dropped), "failed": failed + dropped}

    async def delete_cookies(self, cookies):
        n = 0
        for c in cookies:
            try:
                await self.ctx.clear_cookies(name=c["name"], domain=c["domain"], path=c.get("path") or "/")
                n += 1
            except Exception:
                pass
        return n

    async def dump(self, opts=None):
        # Playwright's object transport recursively walks every IndexedDB
        # record in both processes. For many small records even an already
        # cancelled checkpoint could keep the next action waiting for seconds.
        # The transfer library encodes structured clones into JSON-safe tags.
        # Preserve its object transport for exceptional numeric values.
        raw = await self.eval(TRANSFER_JS + """
const state = await __relayT.dump(opts);
let legacy = false;
const text = JSON.stringify(state, (_, v) => {
  if (typeof v === 'number' && (!Number.isFinite(v) || Object.is(v, -0))) legacy = true;
  return v === undefined ? null : v;
});
return legacy ? state : text;
""", {"opts": opts or {}})
        result = await asyncio.to_thread(json.loads, raw) if isinstance(raw, str) else raw
        if not isinstance(result, dict):
            raise ValueError("invalid page export")
        return result

    async def seed_origin(self, origin, data, replace=False):
        # A handback also restores per-tab storage, so use the actual tab.
        return await self._seed_page(self.page, origin, data, replace)

    async def prime_origin(self, origin, data):
        """A new tab starts with shared site data but no tab history or sessionStorage."""
        if self.page.url != "about:blank" or len(self.pages) != 1:
            raise RuntimeError("fresh tab already navigated")
        self.ctx.remove_listener("page", self.on_popup)
        try:
            helper = await self.ctx.new_page()
            try:
                return await self._seed_page(helper, origin, data, True)
            finally:
                await helper.close()
        finally:
            self.ctx.on("page", self.on_popup)

    async def _seed_page(self, p, origin, data, replace):
        seed_url = origin + "/__relay_seed__"

        async def fulfil(route):
            await route.fulfill(status=200, content_type="text/html", headers={"Referrer-Policy": "no-referrer"},
                                body="<!doctype html><title>seed</title>")
        await p.route(seed_url, fulfil)
        try:
            if p.url == "about:blank" or p.url == self.bootstrap_url:
                await replace_bootstrap(p, seed_url, wait_until="load", timeout=15000)
            else:
                await p.goto(seed_url)
            if p is self.page:
                self.bootstrap_url = seed_url
            # Pass the value as an argument, never as JavaScript source.
            # JSON.parse also keeps a literal "__proto__" property as data.
            try:
                payload = await asyncio.to_thread(json.dumps, data, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
            except ValueError:
                payload = data  # preserve nonfinite JS numbers on the legacy path
            code = TRANSFER_JS + "\nreturn await __relayT.seed(typeof data === 'string' ? JSON.parse(data) : data, opts);"
            r = await p.evaluate(body_fn(code, {"data": 1, "opts": 1}),
                                 {"data": payload, "opts": {"replace": replace}})
        finally:
            await p.unroute(seed_url)
        return r

    async def snapshot(self, scale="css", quality=50):
        p = self.top
        if self.kind == "chromium":
            if self.cdp is None or getattr(self, "_cdp_page", None) is not p:
                self.cdp, self._cdp_page = await self.ctx.new_cdp_session(p), p
            params = {"format": "jpeg", "quality": quality, "optimizeForSpeed": True}
            if scale == "device":
                m = (await self.cdp.send("Page.getLayoutMetrics"))["cssVisualViewport"]
                params["clip"] = {"x": m["pageX"], "y": m["pageY"], "width": m["clientWidth"], "height": m["clientHeight"], "scale": 2}
            r = await asyncio.wait_for(self.cdp.send("Page.captureScreenshot", params), 4)
            return base64.b64decode(r["data"])
        return await p.screenshot(type="jpeg", quality=quality, scale="device" if scale == "device" else "css", timeout=4000,
                                  animations="allow", caret="initial")

    async def input(self, ev):
        p = self.top
        vp = p.viewport_size or {"width": 390, "height": 844}
        k = ev.get("type")
        if k == "tap":
            await p.touchscreen.tap(ev["x"] * vp["width"], ev["y"] * vp["height"])
        elif k == "scroll":
            await p.mouse.move(vp["width"] / 2, vp["height"] / 2)
            await p.mouse.wheel(0, float(ev.get("dy", 0)))
        elif k == "text":
            await p.keyboard.type(ev.get("text", ""))
        elif k == "key":
            await p.keyboard.press(ev.get("key", "Enter"))
        elif k == "back":
            await p.go_back(wait_until="commit")

    async def bot(self, a):
        p = self.top
        op = a["op"]
        if op == "goto":
            return await self.goto(a["url"])
        if op == "click":
            await p.click(a["selector"], timeout=10000)
        elif op == "fill":
            await p.fill(a["selector"], a.get("text", ""), timeout=10000)
        elif op == "type":
            if a.get("selector"):
                await p.click(a["selector"], timeout=10000)
            await p.keyboard.type(a.get("text", ""), delay=float(a.get("delay", 30)))
        elif op == "press":
            await p.keyboard.press(a.get("key", "Enter"))
        elif op == "wait":
            if a.get("selector"):
                await p.wait_for_selector(a["selector"], timeout=float(a.get("ms", 10000)))
            else:
                await asyncio.sleep(float(a.get("ms", 1000)) / 1000)
        elif op == "js":
            return {"result": await self.eval(a["code"], a.get("args") or {})}
        return {}

    async def exec_command(self, event, eval_state=None, timeout=60):
        """One bot command through the phone's executor ported to Python (executor_py, the Standard tier): the result
        object as the phone would post it. One executor per session, as the Mac tier's, so the index map holds across
        commands."""
        import executor_py
        if getattr(self, "agent", None) is None:
            self.agent = executor_py.PyExecutor()
        return await asyncio.wait_for(self.agent.execute(self.top, event, eval_state or {}), timeout + 15)

    async def interrupt(self, reason):
        if getattr(self, "agent", None) is not None:
            self.agent.interrupt(reason)

    async def url(self):
        p = self.top
        try:
            title = await asyncio.wait_for(p.title(), 3)     # a stuck page never answers
        except Exception:
            title = ""
        return {"url": p.url, "title": title, "pages": len(self.pages)}

    async def history(self):
        if self.kind == "chromium":
            try:
                cdp = await self.ctx.new_cdp_session(self.page)
                h = await cdp.send("Page.getNavigationHistory")
                await cdp.detach()
                return [e["url"] for e in h["entries"][: h["currentIndex"]] if e["url"].startswith("http")][-5:]
            except Exception:
                pass
        return [u for u in self.visited[:-1]][-5:]

    async def replay_history(self, urls):
        for u in urls[-3:]:
            await self.goto(u, timeout=15)

    async def memory_mb(self):
        return None

    async def close(self):
        # listed first: the browser can exit and leave a stuck page process behind, with no parent to find it by
        profile = getattr(self, "profile", None)
        procs = await asyncio.to_thread(profile_processes, profile) if profile else []
        try:
            await asyncio.wait_for(self.ctx.close(), CLOSE_TIMEOUT_S)     # a page whose engine is stuck never closes
        except Exception:
            pass
        if procs:
            await asyncio.to_thread(kill_processes, procs)
        if getattr(self, "profile", None):
            shutil.rmtree(self.profile, ignore_errors=True)


# ------------------------------------------------------------------------------------------------ the Mac's WKWebView

class MacWKEngine:
    """The macwk_engine helper: one process, many sessions, JSON lines."""
    kind = "macwk"
    BIN = Path(os.environ.get("RELAY_CLOUD_MACWK", str(Path.home() / "relay-builds/cloudhandoff-cloud/macwk_engine")))

    def __init__(self):
        self.proc, self.seq, self.waiting, self.listeners = None, 0, {}, {}
        self.on_exit = None        # async callback: the helper ended (its sessions with it)
        self.alive = False
        self.closing = False

    async def start(self):
        t = time.time()
        await self._spawn()
        await self.call("ping")
        self.start_ms = int((time.time() - t) * 1000)
        return self

    async def _spawn(self):
        self.proc = await asyncio.create_subprocess_exec(str(self.BIN), stdin=asyncio.subprocess.PIPE,
                                                         stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                                                         limit=64 << 20)
        self.alive = True
        asyncio.create_task(self._read(self.proc))

    async def _read(self, proc):
        while True:
            line = await proc.stdout.readline()
            if not line:
                if proc is not self.proc:
                    return
                self.alive = False
                for f in self.waiting.values():
                    if not f.done():
                        f.set_exception(RuntimeError("macwk helper exited"))
                self.waiting.clear()
                self.listeners.clear()
                if not self.closing:
                    asyncio.create_task(self._respawn())
                return
            try:
                m = json.loads(line)
            except Exception:
                continue
            if "id" in m:
                # A timed-out call may answer late. Never terminate the shared reader over one session.
                waiter = self.waiting.pop(m["id"], None)
                if waiter is not None and not waiter.done():
                    waiter.set_result(m)
            elif "event" in m:
                cb = self.listeners.get(m.get("session"))
                if cb:
                    cb(m)

    async def _respawn(self):
        """The helper ended (a crash, a kill): its sessions are gone. The service gives their sites back; the helper
        starts again (1 s, doubling up to a minute)."""
        if self.on_exit:
            try:
                await self.on_exit()
            except Exception:
                pass
        delay = 1.0
        while not self.closing:
            await asyncio.sleep(delay)
            try:
                await self._spawn()
                await self.call("ping")
                return
            except Exception:
                delay = min(60.0, delay * 2)

    async def call(self, cmd, **kw):
        if not self.alive:
            raise RuntimeError("macwk helper is not running")
        self.seq += 1
        request_id = self.seq
        f = asyncio.get_running_loop().create_future()
        self.waiting[request_id] = f
        try:
            self.proc.stdin.write((json.dumps({"id": request_id, "cmd": cmd, **kw}) + "\n").encode())
            await self.proc.stdin.drain()
            m = await asyncio.wait_for(f, kw.get("timeout", 30) + 15)
        finally:
            self.waiting.pop(request_id, None)
        if not m.get("ok"):
            raise RuntimeError(f"macwk {cmd}: {m.get('error')}")
        return m

    async def open(self, ua, viewport, notify, site=None, profile=None):
        # the helper applies the address rule itself (a navigation policy and a content rule list) and accepts an
        # unverifiable certificate only for the configured lab hosts (RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS, inherited)
        self.seq += 1
        sid = f"s{self.seq}-{int(time.time())}"
        s = MacWKSession(self, sid, notify)
        self.listeners[sid] = s.on_event
        prelude = CLOUD_PRELUDE + "globalThis.__relayNotify = (x) => window.webkit.messageHandlers.relay.postMessage(x);"
        scripts = [prelude, OBSERVER_JS]
        # WKWebView supports a custom User-Agent and the viewport. Locale, time zone and
        # backing scale are native to this host, not per-session settings.
        try:
            await self.call("open", session=sid, ua=ua or device_context(profile).get("user_agent"),
                            viewport=device_viewport(viewport), initScripts=scripts)
        except (Exception, asyncio.CancelledError):
            self.listeners.pop(sid, None)
            raise
        return s


class MacWKSession(EngineSession):
    kind = "macwk"

    def __init__(self, engine, sid, notify):
        self.engine, self.sid, self.notify = engine, sid, notify
        self.visited, self.pages = [], 1

    def on_event(self, m):
        ev = m.get("event")
        if ev == "message":
            self.notify({"page": m.get("page", 0), "body": m.get("body")})
        elif ev == "nav":
            u = m.get("url") or ""
            if u.startswith("http"):
                self.visited.append(u)
                del self.visited[:-50]
            self.notify({"event": "nav", "url": u})
        elif ev == "popup":
            self.pages += 1
            self.notify({"event": "popup", "url": m.get("url")})
        elif ev == "pageClosed":
            self.pages = max(1, self.pages - 1)

    async def exec_command(self, event, eval_state=None, timeout=60):
        """One bot command through the app's own executor (macwk_engine links RelayAgentBrowser): the result object
        as the phone would post it."""
        r = await self.engine.call("exec", session=self.sid, command=event, eval=eval_state or {}, timeout=timeout)
        return r.get("result") or {"ok": False, "error": "no_result"}

    async def interrupt(self, reason):
        await self.engine.call("interrupt", session=self.sid, reason=reason)

    async def eval(self, code, args=None, page=None):
        kw = {"session": self.sid, "code": code, "args": args or {}}
        if page is not None:
            kw["page"] = page
        return (await self.engine.call("eval", **kw)).get("result")

    async def goto(self, url, timeout=25):
        t = time.time()
        ok, why = await NP.check_url(url)
        if not ok:
            return {"url": None, "status": f"blocked: {why}", "blocked": why, "ms": 0}
        try:
            m = await self.engine.call("load", session=self.sid, page=0, url=url, timeout=timeout)
            return {"url": m.get("url"), "status": None, "ms": int((time.time() - t) * 1000)}
        except Exception as e:
            return {"url": url, "status": f"error {e}", "ms": int((time.time() - t) * 1000)}

    async def cookies(self):
        cs = (await self.engine.call("cookies", session=self.sid)).get("cookies", [])
        for c in cs:
            c.setdefault("hostOnly", not c["domain"].startswith("."))
        return cs

    async def set_cookies(self, cookies):
        m = await self.engine.call("setCookies", session=self.sid, cookies=cookies)
        have = {(c["name"], c["domain"].lstrip("."), c.get("path") or "/") for c in await self.cookies()}
        dropped = [{"name": c["name"], "domain": c["domain"], "why": "not in the jar after import"}
                   for c in cookies if (c["name"], c["domain"].lstrip("."), c.get("path") or "/") not in have]
        return {"set": len(cookies) - len(dropped), "failed": dropped}

    async def delete_cookies(self, cookies):
        return (await self.engine.call("deleteCookies", session=self.sid, cookies=cookies)).get("deleted", 0)

    async def seed_origin(self, origin, data, replace=False):
        await self.engine.call("loadHTML", session=self.sid, page=0, baseURL=origin + "/__relay_seed__")
        return await self.eval(TRANSFER_JS + "\nreturn await __relayT.seed(data, opts);", {"data": data, "opts": {"replace": replace}}, page=0)

    async def snapshot(self, scale="css", quality=50):
        m = await self.engine.call("snapshot", session=self.sid, scale=2 if scale == "device" else 1, quality=quality)
        return base64.b64decode(m["jpeg"])

    async def _vp(self):
        return await self.eval("return {w: innerWidth, h: innerHeight};")

    async def input(self, ev):
        k = ev.get("type")
        if k == "tap":
            vp = await self._vp()
            await self.engine.call("tap", session=self.sid, x=ev["x"] * vp["w"], y=ev["y"] * vp["h"])
        elif k == "scroll":
            await self.engine.call("scroll", session=self.sid, dy=float(ev.get("dy", 0)))
        elif k == "text":
            await self.engine.call("type", session=self.sid, text=ev.get("text", ""))
        elif k == "key":
            await self.engine.call("key", session=self.sid, key=ev.get("key", "Enter"))
        elif k == "back":
            await self.eval("history.back(); return true;")

    async def bot(self, a):
        op = a["op"]
        if op == "goto":
            return await self.goto(a["url"])
        if op == "click":
            r = await self.eval("const e = document.querySelector(sel); if (!e) return false; e.scrollIntoView({block: 'center'}); "
                                "const b = e.getBoundingClientRect(); return {x: b.left + b.width / 2, y: b.top + b.height / 2};",
                                {"sel": a["selector"]})
            if not r:
                raise RuntimeError("no element " + a["selector"])
            await self.engine.call("tap", session=self.sid, x=r["x"], y=r["y"])
        elif op == "fill":
            await self.eval(TRANSFER_JS + "\nreturn await __relayT.restoreState({fields: [{sel, kind: 'input', value}]});",
                            {"sel": a["selector"], "value": a.get("text", "")})
        elif op == "type":
            if a.get("selector"):
                await self.bot({"op": "click", "selector": a["selector"]})
            await self.engine.call("type", session=self.sid, text=a.get("text", ""))
        elif op == "press":
            await self.engine.call("key", session=self.sid, key=a.get("key", "Enter"))
        elif op == "wait":
            if a.get("selector"):
                end = time.time() + float(a.get("ms", 10000)) / 1000
                while time.time() < end and not await self.eval("return !!document.querySelector(s);", {"s": a["selector"]}):
                    await asyncio.sleep(0.2)
            else:
                await asyncio.sleep(float(a.get("ms", 1000)) / 1000)
        elif op == "js":
            return {"result": await self.eval(a["code"], a.get("args") or {})}
        return {}

    async def url(self):
        m = await self.engine.call("state", session=self.sid)
        pages = m.get("pages") or [{}]
        top = pages[m.get("top", 0)] if pages else {}
        return {"url": top.get("url"), "title": top.get("title"), "pages": len(pages)}

    async def history(self):
        return self.visited[:-1][-5:]

    async def replay_history(self, urls):
        for u in urls[-3:]:
            await self.goto(u, timeout=15)

    async def close(self):
        try:
            await self.engine.call("close", session=self.sid)
        except Exception:
            pass
        self.engine.listeners.pop(self.sid, None)


# ------------------------------------------------------------------------------------------------ the iOS Simulator's WKWebView

class IOSSimEngine(MacWKEngine):
    """The prototype app in executor mode (CH_EXECUTOR=1) on a second simulator: iOS WKWebView, the phone's engine.
    Same command protocol as macwk, carried over the server's HTTP queue (/v1/exec/next, /v1/exec/result)."""
    kind = "iossim"

    def __init__(self, server):
        super().__init__()
        self.server = server

    async def start(self):
        t = time.time()
        await self.call("ping", timeout=20)
        self.start_ms = int((time.time() - t) * 1000)
        return self

    async def call(self, cmd, **kw):
        self.seq += 1
        m = await self.server.exec_call({"id": self.seq, "cmd": cmd, **kw}, kw.get("timeout", 30) + 15)
        for ev in m.pop("events", []) or []:
            cb = self.listeners.get(ev.get("session"))
            if cb:
                cb(ev)
        if not m.get("ok"):
            raise RuntimeError(f"iossim {cmd}: {m.get('error')}")
        return m
