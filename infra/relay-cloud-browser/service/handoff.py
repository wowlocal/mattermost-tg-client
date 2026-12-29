"""Moving a page's state into an engine session and out of it, and the signed-in check (from the prototype's
cloud_server.py, ~/Developer/relay-cloud-handoff). Never logs cookie, storage or typed values.
"""
import asyncio
import hashlib
import ipaddress
import json
import secrets
import time
from urllib.parse import urlparse

import engines as E
import netpolicy as NP

REFUSAL_MARKERS = ["cf-chl", "challenge-platform", "Just a moment", "Attention Required", "_Incapsula_", "px-captcha",
                   "Access Denied", "captcha-delivery.com", "geo.captcha-delivery", "Pardon Our Interruption"]

WAIT = "const sleep = (ms) => new Promise(r => setTimeout(r, ms));\n"
LAB_PROBE = WAIT + """
for (let i = 0; i < 40; i++) { if (window.__lab) return window.__lab; await sleep(250); }
return {signedIn: false, user: null, detail: 'no answer'};
"""
GENERIC_SIGNALS = E.TRANSFER_JS + WAIT + """
{ const t0 = Date.now(); let last = -1, since = Date.now();
  while (Date.now() - t0 < 1500) {
    const n = globalThis.__relayObs ? globalThis.__relayObs.counts().apiCalls : 0;
    if (n !== last) { last = n; since = Date.now(); }
    if (document.readyState === 'complete' && Date.now() - since >= 250 && Date.now() - t0 >= 150) break;
    await sleep(50);
  } }
const s = __relayT.pageSignature();
const txt = (document.body && document.body.innerText || '').slice(0, 20000);
const links = [...document.querySelectorAll('a,button,[role=button]')].map(e => (e.innerText || e.value || e.getAttribute('aria-label') || '') + ' ' + (e.getAttribute('href') || '')).join('\\n');
s.logoutAffordance = /(log ?out|sign ?out|logout|signout)/i.test(links);
s.loginAffordance = /(^|\\n)\\s*(log ?in|sign ?in)\\b/i.test(links) || /\\b(log ?in|sign ?in)\\b/i.test(links.slice(0, 4000));
s.signedOutText = /\\b(signed out|logged out|session (has )?expired|please (log|sign) ?in|you are not (logged|signed) in)\\b/i.test(txt.slice(0, 5000));
// A passwordless login can occupy the same SPA address as the signed-in page.
// Look at visible login controls, never conversation text or field values.
const shown = e => {
  if (!e || !e.getClientRects || !e.getClientRects().length || (e.closest && e.closest('[hidden],[aria-hidden=true]'))) return false;
  const css = getComputedStyle(e);
  return css.visibility !== 'hidden' && css.display !== 'none' && css.opacity !== '0';
};
const visible = q => [...document.querySelectorAll(q)].some(shown);
const labels = [...document.querySelectorAll('h1,h2,h3,[role=heading],button,[role=button],form label')].filter(shown)
  .map(e => (e.innerText || e.getAttribute('aria-label') || '').trim().slice(0, 160));
const loginAction = /^(?:(?:log[ -]?in|sign[ -]?in|войти|вход)(?:\\s|$)|авторизац)/i;
const challenge = /(?:\\bqr(?:[ -]?code)?\\b|qr[- ]?код|phone number|номер(?:у|ом)? телефона|одноразов|one[- ]time|verification code)/i;
const gateControl = labels.some(v => loginAction.test(v) && challenge.test(v));
const authForm = visible('input[autocomplete=one-time-code],form input[type=tel],form input[autocomplete=username]');
s.authGate = gateControl || (authForm && labels.some(v => loginAction.test(v)));
if (/^web\\.telegram\\.org(?::443)?$/i.test(s.host || '') && /^\\/(?:a|k)(?:\\/|$)/.test(s.path || '')) {
  const loggedOut = visible('#auth-pages,#auth-qr-form,.is-auth .auth-form,.auth-form .auth-button,.page-signQR.active');
  const inside = visible('#Main #LeftColumn,#Main #MiddleColumn,#main-columns #column-left,#main-columns #column-center,.page-chats.active .chatlist');
  s.authGate = loggedOut || (!inside && s.authGate);
  s.clientReady = inside && !s.authGate;
}
const c = globalThis.__relayObs ? globalThis.__relayObs.counts() : {authFailures: 0, apiCalls: 0};
s.authFailures = c.authFailures; s.apiCalls = c.apiCalls; s.lastAuth = c.lastAuth || null;
const html = ((document.title || '') + ' ' + (document.documentElement.outerHTML || '').slice(0, 60000)).toLowerCase();
s.wall = ['cf-chl', 'challenge-platform', 'just a moment', 'captcha-delivery', 'px-captcha', 'press & hold', 'access denied', 'pardon our interruption', 'verify you are human'].find(m => html.includes(m)) || null;
return s;
"""

# GENERIC_SIGNALS is shared byte-for-byte with shipped mobile clients.
# Document identity is ephemeral worker state, never part of a phone signature.
REVIEW_SIGNALS = ("const sig = await (async () => {\n" + GENERIC_SIGNALS +
                  "\n})(); return {...sig, documentStart: performance.timeOrigin};")


def ms(a, b):
    return int((b - a) * 1000)


def site_of_host(host):
    """The wire's site rule (docs/relay-cloud-wire.md): registrable domain; a.b.<IP>.sslip.io/nip.io → <IP>.sslip.io;
    an IP is its own site; the last two labels otherwise (with a few two-label public suffixes)."""
    host = (host or "").lower().strip(".")
    if not host:
        return ""
    try:
        ipaddress.ip_address(host)
        return host
    except ValueError:
        pass
    labels = host.split(".")
    for svc in ("sslip.io", "nip.io"):
        if host.endswith("." + svc) and len(labels) >= 6:
            return ".".join(labels[-6:])          # 127.0.0.1.sslip.io
    if host == "localtest.me" or host.endswith(".localtest.me"):
        return "localtest.me"
    two = {"co.uk", "org.uk", "ac.uk", "com.au", "net.au", "co.jp", "com.br", "co.nz", "com.tr", "co.za", "com.cn"}
    if len(labels) >= 3 and ".".join(labels[-2:]) in two:
        return ".".join(labels[-3:])
    return ".".join(labels[-2:]) if len(labels) >= 2 else host


def site_of_url(url):
    return site_of_host(urlparse(url or "").hostname or "")


def host_matches(cookie_domain, host):
    d = (cookie_domain or "").lstrip(".").lower()
    h = (host or "").lower()
    return h == d or h.endswith("." + d)


def unexpired(c):
    if c.get("session") or c.get("expires") is None:
        return True
    try:
        return float(c["expires"]) > time.time()
    except (TypeError, ValueError):
        return False


def cookie_key(c):
    return (c["name"], c["domain"].lstrip(".").lower(), c.get("path") or "/")


def cookie_wire_key(c):
    """The device's key: name|domain|path, lower case (CloudTransfer / Transfer.key)."""
    return f"{c['name']}|{c['domain'].lstrip('.')}|{c.get('path') or '/'}".lower()


def host_in_site(host, site):
    """Whether a host belongs to the site the plugin named. The plugin owns the site rule (the public suffix list), so
    this only asks "the site itself or a subdomain of it", which holds whatever the suffix rule was."""
    h = (host or "").lstrip(".").lower()
    s = (site or "").lower()
    return bool(s) and (h == s or h.endswith("." + s))


def in_site(c, site):
    return host_in_site(c.get("domain"), site)


PLAY_HOSTS_LIMIT = 16


def cookie_in_play(c, site, play_hosts=()):
    """A cookie the hand-off carries: the site's, or one the main frame's own hosts in play get (an identity provider
    the page went through: its session is what a silent sign-in needs; the phone's import filter names those hosts and
    never a public suffix). A bare top-level domain never counts."""
    if in_site(c, site):
        return True
    d = (c.get("domain") or "").lstrip(".").lower()
    return "." in d and any(host_matches(d, h) for h in play_hosts)


def origin_in_site(origin, site):
    u = urlparse(origin or "")
    return u.scheme in ("http", "https") and host_in_site(u.hostname, site)


def page_url_in_site(url, site):
    """An http(s) address of the site: the only kind a takeover opens (a synced URL is the device's word)."""
    u = urlparse(url or "")
    return u.scheme in ("http", "https") and host_in_site(u.hostname, site)


MISSING_SIGN_OUT = "the phone's page offers sign-out, the cloud's does not"


AUTH_SCREEN = "the destination requires sign-in"
APP_NOT_READY = "the signed-in application is not ready"


def telegram_app(host, path):
    return str(host or "").lower() in ("web.telegram.org", "web.telegram.org:443") and (
        (path or "").split("/")[:2] in (["", "a"], ["", "k"]))


def generic_verdict(phone_sig, cloud_sig):
    """Whether the cloud page is as signed in as the phone's. Every comparison uses a signal only when the phone
    reported it. Older devices send just transfer.js's pageSignature(). Newer ones also send UI and API signals.
    A missing phone signal used to count as "no". That rejected signed-in pages with links to wp-login.php
    or a hidden "Sign in" button."""
    if not cloud_sig:
        return False, "no page"
    ps = phone_sig or {}
    has = lambda k: k in ps                                                  # noqa: E731
    if cloud_sig.get("wall") and not ps.get("wall"):
        return False, f"the site served the cloud a challenge or block page the phone did not get ({cloud_sig['wall']})"
    if cloud_sig.get("authGate"):
        return False, AUTH_SCREEN
    if ((telegram_app(ps.get("host"), ps.get("path")) or
         telegram_app(cloud_sig.get("host"), cloud_sig.get("path"))) and cloud_sig.get("clientReady") is not True):
        return False, APP_NOT_READY
    if has("lastAuth") and cloud_sig.get("lastAuth") == "denied" and ps.get("lastAuth") == "ok":
        return False, "the cloud page's latest API call was refused (401/403); the phone's latest succeeded"
    if has("authFailures") and (cloud_sig.get("authFailures") or 0) > (ps.get("authFailures") or 0):
        return False, f"the cloud page's own API calls got {cloud_sig['authFailures']} 401/403 answers"
    if has("signedOutText") and cloud_sig.get("signedOutText") and not ps.get("signedOutText"):
        return False, "the cloud page says it is signed out; the phone's did not"
    if has("passwordField") and cloud_sig.get("passwordField") and not ps.get("passwordField"):
        return False, "the cloud landed on a page with a password field"
    if has("loginPath") and cloud_sig.get("loginPath") and not ps.get("loginPath"):
        return False, f"the cloud landed on a sign-in path ({cloud_sig.get('path')})"
    if has("logoutAffordance") and ps.get("logoutAffordance") and not cloud_sig.get("logoutAffordance"):
        return False, MISSING_SIGN_OUT
    # A sign-in link is not a sign of being signed out: on Russian shops (Perekrestok, 5ka) the guest header always
    # has "Войти" and an href with "login", and the phone's signal is read earlier in the page's render than the
    # cloud's (after load), so the phone often reports loginAffordance=false where the cloud reports true. Compared
    # only when the page itself says it is signed out (signedOutText / loginPath / passwordField above).
    return True, "pages match"


def probe_for(url):
    u = urlparse(url or "")
    if E.lab_host(u.hostname) and (u.hostname or "").startswith(("lab.", "a.lab.")) and u.path.startswith("/app/"):
        return LAB_PROBE
    return None


async def import_state(es, bundle, page_url, page_state=None, site=None, play_hosts=()):
    """Cookies of the site (the import filter: only the hand-off's site), storage of its origins (from a blank document of
    each), then the page and its scroll/fields. Returns timings and counts, no values."""
    t0 = time.time()
    if site and not page_url_in_site(page_url, site):
        return {"blocked": "the page's address is not an http(s) address of the site"}
    ok, why = await NP.check_url(page_url)
    if not ok:
        return {"blocked": why}
    cookies = [c for c in bundle.get("cookies", []) if unexpired(c) and (site is None or cookie_in_play(c, site, play_hosts))]
    res = await es.set_cookies(cookies)
    t_ck = time.time()
    seeded = {}
    for origin, data in (bundle.get("origins") or {}).items():
        if not data or (site and not origin_in_site(origin, site)):
            continue
        try:
            seeded[origin] = await es.seed_origin(origin, data, replace=True)
        except Exception as e:
            seeded[origin] = {"error": type(e).__name__}
    t_st = time.time()
    nav = await es.goto(page_url)
    t_ld = time.time()
    restored = None
    if page_state:
        try:
            restored = await es.restore_state(page_state)
        except Exception as e:
            restored = {"error": type(e).__name__}
    # A browser can draw a normal-looking page despite a failed IndexedDB
    # transaction. Keep errors at the worker, only return a completeness bit.
    required = E.origin_of(page_url)
    source = (bundle.get("origins") or {}).get(required)
    report = seeded.get(required)
    fields = page_state.get("fields") if isinstance(page_state, dict) else None
    incomplete = (not isinstance(res, dict) or bool(res.get("failed")) or
                  not isinstance(source, dict) or not isinstance(report, dict) or
                  bool(report.get("errors") or report.get("error")) or
                  bool(source.get("error") or source.get("idbSkipped") or source.get("nonExtractableKeys")) or
                  (bool(page_state) and (not isinstance(restored, dict) or bool(restored.get("error")))) or
                  (bool(fields) and (restored.get("changedDocument") or restored.get("missing") or
                                     restored.get("fields") != len(fields))) or
                  not isinstance(nav, dict) or bool(nav.get("blocked")) or
                  (isinstance(nav.get("status"), int) and nav["status"] >= 400) or
                  str(nav.get("status")).startswith("error"))
    return {"incomplete": incomplete, "cookies": len(cookies), "cookie_failed": (res or {}).get("failed", []), "origins": len(seeded), "nav": nav,
            "restored": restored, "partitions": {cookie_key(c): c["partition"] for c in cookies if c.get("partition")},
            "timings": {"cookies_ms": ms(t0, t_ck), "storage_ms": ms(t_ck, t_st), "load_ms": ms(t_st, t_ld),
                        "state_ms": ms(t_ld, time.time())}}


async def export_state(es, site, partitions=None, play_hosts=()):
    """The site's cookies, the current page's origin storage and page state, from a live engine session. A page whose
    main frame is on another registrable domain (an identity provider, a payment or 3-D Secure page) brings that site's
    cookies too (`extra_site`; docs/relay-cloud-first.md, review #11): the person continues the flow there on the phone."""
    u = await es.url()
    url = u.get("url") or ""
    here = site_of_url(url) if url.startswith("http") else ""
    extra = here if here and here != site and not host_in_site(here, site) else ""
    # the other site's cookies: only those the main frame's own host gets (the service's site rule is rough: a page on
    # x.github.io must not bring every github.io cookie; review 2, #18)
    host = (urlparse(url).hostname or "") if extra else ""
    cookies = [c for c in await es.cookies() if cookie_in_play(c, site, play_hosts) or (extra and host_matches(c.get("domain"), host))]
    for c in cookies:
        if not c.get("partition") and partitions and cookie_key(c) in partitions:
            c["partition"] = partitions[cookie_key(c)]
    origins = {}
    if url.startswith("http"):
        try:
            origins[E.origin_of(url)] = await es.dump({})
        except Exception as e:
            origins[E.origin_of(url)] = {"error": type(e).__name__}
    page_state = (origins.get(E.origin_of(url)) or {}).get("pageState") if url.startswith("http") else None
    # A redirect during cookie or database reads can otherwise bind a
    # different document's state to the first origin.
    if url.startswith("http"):
        if (await es.url()).get("url") != url or not isinstance(page_state, dict) or page_state.get("url") != url:
            raise RuntimeError("document changed during export")
    return {"url": url, "title": u.get("title"), "cookies": cookies, "origins": origins, "pageState": page_state,
            "extra_site": extra or None}


def fingerprint(state):
    """Include navigation and unsaved form edits even when the site wrote no cookies or storage."""
    h = hashlib.sha256()
    h.update(json.dumps([state.get("url"), state.get("pageState")], sort_keys=True, separators=(",", ":")).encode())
    for c in sorted(state.get("cookies") or [], key=lambda c: cookie_wire_key(c)):
        h.update(cookie_wire_key(c).encode())
        h.update((c.get("value") or "").encode())
    # Include durable databases, caches and explicit deletion. Structured
    # encoding preserves field boundaries and distinguishes empty state.
    origins = {o: {k: (d or {}).get(k) for k in ("localStorage", "sessionStorage", "indexedDB",
                                                  "cacheStorage", "nonExtractableKeys", "idbSkipped", "error")}
               for o, d in (state.get("origins") or {}).items()}
    h.update(json.dumps(origins, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode())
    return h.hexdigest()


def reviewable(sig, origin, *, source=False):
    """Only ambiguity about an account menu can be deferred. A positive
    sign-out, challenge, or a failed API observation cannot be overruled by a model."""
    return bool(isinstance(sig, dict) and origin and sig.get("host") == urlparse(origin).netloc and
                sig.get("authGate") is False and sig.get("loginPath") is False and
                sig.get("passwordField") is False and sig.get("signedOutText") is False and
                not sig.get("wall") and sig.get("clientReady") is not False and
                sig.get("lastAuth") != "denied" and (source or not sig.get("authFailures")))


class ReturnReview:
    """Read-only until the same task acknowledges its last observation.

    Exists only on one live page, never in the shared jar or a checkpoint.
    A challenge binds to the document, URL and observation that generated it.
    It is not approval for any action on the user's behalf.
    """
    def __init__(self, origin):
        self.origin = origin
        self.pending = None

    async def current(self, es):
        sig = await es.eval(REVIEW_SIGNALS)
        url = (await es.url()).get("url") or ""
        if (E.origin_of(url) != self.origin or not reviewable(sig, self.origin)
                or not sig.get("documentStart") or sig.get("path") != urlparse(url).path):
            return None
        return (url, sig["documentStart"])

    async def snapshot(self, es, cmd, grant, timeout):
        previous, self.pending = self.pending, None
        args = cmd.get("args") or {}
        if isinstance(args, str):
            args = json.loads(args)
        ack = args.get("accept_return") if isinstance(args, dict) else None
        unavailable = {"ok": False, "error": "return_unverified",
                       "outcome": "The returned page could not be verified. No action ran. Tell the person in chat."}
        before = await self.current(es)
        if not before:
            return unavailable
        result = await es.exec_command(cmd, grant, timeout=timeout)
        if not result.get("ok"):
            return result if result.get("error") == "page_frozen" else unavailable
        # A redirect, late login screen or intervening reload invalidates
        # the observation, even if the request was initially on the right site.
        if (result.get("url") != before[0] or result.get("blockers") or
                not (result.get("observation") or result.get("observation_data")) or
                await self.current(es) != before):
            return unavailable
        if previous and ack == previous[0] and before == previous[1] and time.monotonic() < previous[2]:
            result["return_review"] = "accepted"
        else:
            self.pending = (secrets.token_hex(12), before, time.monotonic() + 120)
            result.update(return_review="inspect", return_review_id=self.pending[0])
        return result


async def check(es, phone_sig=None, *, review_origin=None):
    """The signed-in check: the lab's probe where known, else the generic detector against the phone's page."""
    u = await es.url()
    probe = probe_for(u.get("url") or "")
    signals = REVIEW_SIGNALS if review_origin else GENERIC_SIGNALS
    try:
        sig = await es.eval(signals)
    except Exception:
        sig = None
    if probe:
        try:
            r = await es.eval(probe, {"expect": None})
        except Exception as e:
            r = {"signedIn": False, "detail": f"probe error {type(e).__name__}"}
        r = r or {"signedIn": False, "detail": "no answer"}
        r["method"] = "site probe"
        if sig and sig.get("wall") and r.get("signedIn") and not (phone_sig or {}).get("wall"):
            r["signedIn"], r["detail"] = False, "the site served the cloud a challenge or block page"
    else:
        ok, why = generic_verdict(phone_sig, sig)
        # A late account menu can be the only missing signal on a signed-in SPA.
        # Re-read the same document. Never replay a navigation or weaken a verdict.
        for delay in (1.0, 0.8, 1.2, 1.4, 1.6):
            if (why == MISSING_SIGN_OUT and review_origin and
                    E.origin_of(u.get("url") or "") == review_origin and
                    reviewable(phone_sig, review_origin, source=True) and reviewable(sig, review_origin) and
                    sig.get("documentStart")):
                # The worker may own this fully restored page for inspection.
                # Do not advertise a verified login or wait for a closed menu.
                return {"signedIn": False, "detail": why, "method": "generic detector",
                        "review": ReturnReview(review_origin)}
            if ok or not sig or (delay != 1.0 and why not in (MISSING_SIGN_OUT, APP_NOT_READY, AUTH_SCREEN)):
                break
            if (delay > 1.2 and why == MISSING_SIGN_OUT) or (delay > 1.0 and why == AUTH_SCREEN):
                break
            await asyncio.sleep(delay)
            try:
                sig = await es.eval(signals)
                ok, why = generic_verdict(phone_sig, sig)
            except Exception:
                break
        # A visible login prompt must also fail a background recovery for
        # which the server has no current phone signature. A genuinely new
        # navigation is unaffected (the worker handles fresh pages separately).
        r = {"signedIn": ok, "detail": why, "method": "generic detector",
             "requiresSignIn": why in (AUTH_SCREEN, APP_NOT_READY) or
             (not ok and telegram_app(urlparse(u.get("url") or "").netloc, urlparse(u.get("url") or "").path))}
    return r
