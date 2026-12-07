#!/usr/bin/env python3
"""End-to-end check of the hidden tab (relay.browse) using the person's browser session, its opt-out, site checks, and
the bot's debug tools (docs/relay-agent-browser.md, "Native helpers" and "Debugging an app's data refresh"), on a
simulator with a debug build of Relay signed in to mmdev, without a model:

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \\
    tools/relay_hidden_tab_smoke.py --udid <sim> --user <person id> --channel <DM id> --shots DIR [--no-internet]

Cases (each prints PASS/FAIL; index.json in --shots):
  1-3   the person signs out, then signs in to the session test site in Relay's visible browser (Browser tile, real
        form post); an app's hidden tab then reads the signed-in API (shared, the default), while session: 'isolated'
        does not (401), nor relay.fetch with session: 'isolated'; relay.fetch shares by default
  4     an isolated hidden tab on a page that needs a sign-in answers needs_person [login] with url, status, title,
        phase; the visible screen did not change during the hidden tabs (no browser opened, no person page)
  5-7   site checks: one that clears by itself in 2 s is waited out (with and without waitFor); one that never clears
        answers needs_person [challenge] within about the persistence window, not wait_timeout
  8     relay.log lines and every helper outcome are in the app's log (bot command app_log)
  9     app_browse_debug (bot command) on the signed-in page: report with status, title, timings, cookie names (the
        session cookie's value appears nowhere in the answer), console, a picture
  10    app_snapshot with browse: true runs the page's relay.browse offscreen (its call in the report)
  11-13 (internet) the Ёлка widget as the owner had it: app_browse_debug with its own parser says wait_timeout on a
        page that loaded (HTTP 200, the product's title); the fixed widget refreshes its price in the hidden tab; its
        widget snapshot with browse: true shows the call
The session test site (tools/relay-agent-browser-testpage/session-server.py) is started on 127.0.0.1:8894 if needed.
"""
import argparse, base64, importlib.util, json, os, re, socket, subprocess, sys, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SITE = "http://127.0.0.1:8894"
OZON = "https://www.ozon.ru/product/elka-iskusstvennaya-novogodnyaya-150-sm-rozhdestvenskaya-5812004429/"

spec = importlib.util.spec_from_file_location("smoke", os.path.join(HERE, "relay-agent-browser-smoke.py"))
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)


class Run:
    def __init__(self, a):
        self.a = a
        self.base, self.token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
        self.results = []
        os.makedirs(a.shots, exist_ok=True)

    # MARK: plumbing

    def remote(self, group, *args, timeout="60"):
        out = subprocess.run([sys.executable, os.path.join(HERE, "relay-remote.py"), self.a.udid, group, *args], capture_output=True,
                             text=True, env=dict(os.environ, RELAY_REMOTE_TIMEOUT=timeout))
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"error": out.stderr.strip() or out.stdout.strip()}
        extra = result.get("extra", {})
        if not result.get("ok"):
            extra["error"] = result.get("error")
        return extra

    def apps(self, *args, timeout="60"):
        return self.remote("apps", *args, timeout=timeout)

    def js(self, app, code, timeout="90"):
        out = self.apps("do=js", "app=" + app, "code=" + code, timeout=timeout)
        return out.get("value") if "value" in out else {"_error": out.get("error")}

    def browser_js(self, code):
        return self.remote("agent-browser", "do=js", "which=top", "code=" + code)

    def check(self, label, ok, detail=""):
        self.results.append({"check": label, "ok": bool(ok), "detail": detail if isinstance(detail, str) else json.dumps(detail, ensure_ascii=False)[:1500]})
        print(("PASS " if ok else "FAIL ") + label + ("" if ok else "\n     " + self.results[-1]["detail"]))

    def shot(self, name):
        path = os.path.join(self.a.shots, name + ".png")
        subprocess.run(["xcrun", "simctl", "io", self.a.udid, "screenshot", path], capture_output=True)
        return path

    def plugin(self, method, path, body=None):
        return smoke.http(self.base, self.token, method, "/plugins/org.relaychat.browser" + path, body)

    def command(self, action, args, timeout=90):
        return smoke.command(self.base, self.token, self.a.user, self.a.channel, action, args, timeout)

    def push(self, slug, folder, name):
        files = {}
        for root, _, names in os.walk(folder):
            for n in names:
                p = os.path.join(root, n)
                files[os.path.relpath(p, folder)] = base64.b64encode(open(p, "rb").read()).decode()
        status, apps = self.plugin("GET", "/v1/apps?user_id=" + self.a.user)
        listed = apps.get("apps") if isinstance(apps, dict) else apps
        app = next((x for x in listed or [] if x.get("slug") == slug or x.get("id") == slug), None)
        if app is None:
            status, app = self.plugin("POST", "/v1/apps", {"user_id": self.a.user, "channel_id": self.a.channel, "slug": slug, "name": name, "icon": "", "color": ""})
        status, pushed = self.plugin("POST", f"/v1/apps/{app['id']}/versions", {"files": files, "message": "hidden tab smoke"})
        self.apps("do=pull")
        return app["id"], (pushed.get("version") or {}).get("id")

    def browse(self, app, url, fn="() => document.body.innerText.slice(0, 400)", opts=None):
        options = dict({"interactive": False, "detail": True}, **(opts or {}))
        code = ("const t0 = performance.now(); try { const out = await relay.browse(%s, %s, %s); return {ok: true, ms: Math.round(performance.now() - t0), out}; }"
                " catch (e) { return {ok: false, ms: Math.round(performance.now() - t0), code: e.code, message: e.message, blockers: e.blockers, url: e.url,"
                " status: e.status, title: e.title, phase: e.phase, session: e.session, waited_ms: e.waited_ms}; }") % (json.dumps(url), fn, json.dumps(options))
        return self.js(app, code)

    def fetch(self, app, url, init=None):
        code = ("try { const r = await relay.fetch(%s, %s); return {status: r.status, text: (await r.text()).slice(0, 300)}; }"
                " catch (e) { return {error: e.code, message: e.message}; }") % (json.dumps(url), json.dumps(init or {}))
        return self.js(app, code)

    def top(self):
        st = self.apps("do=state")
        return {"top": st.get("top"), "personPage": st.get("personPage") or ""}

    # MARK: the visible browser

    def visible_browser(self, path, settle=2.0):
        """Relay's visible in-app browser (the Browser tile) at the session site's path."""
        self.apps("do=browser-tile")
        time.sleep(1.5)
        r = self.browser_js("location.href = %s; return 'ok'" % json.dumps(SITE + path))
        time.sleep(settle)
        return r

    def sign_in_visibly(self):
        self.visible_browser("/logout")
        self.visible_browser("/login?return_to=/account")
        r = self.browser_js("const f = document.querySelector('form'); f.querySelector('[name=username]').value = 'hiddentab';"
                            " f.querySelector('[name=password]').value = 'relay'; setTimeout(() => f.submit(), 50); return location.href")
        time.sleep(2.5)
        where = self.browser_js("return location.href + ' | ' + document.title")
        self.shot("02-visible-browser-signed-in")
        self.remote("agent-browser", "do=close-browser")
        time.sleep(1.0)
        return r, where

    # MARK: cases

    def ensure_site(self):
        with socket.socket() as s:
            if s.connect_ex(("127.0.0.1", 8894)) == 0:
                return
        subprocess.Popen([sys.executable, os.path.join(HERE, "relay-agent-browser-testpage", "session-server.py"), "--port", "8894"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        time.sleep(1.0)

    def run(self):
        a = self.a
        self.ensure_site()
        probe, _ = self.push("hidden-tab-probe", os.path.join(HERE, "relay-hidden-tab-fixtures", "probe"), "Hidden Tab Probe")
        self.apps("do=tab")
        opened = self.apps("do=open", "app=" + probe)
        self.check("0. the probe app opens", (opened.get("load") or {}).get("open") is not False and not opened.get("error"), opened.get("load") or opened.get("error"))
        self.command("app_log", {"app": probe, "clear": True}, timeout=30)

        # 1-3: the visible browser's session reaches the hidden tab; the opt-out does not.
        self.visible_browser("/logout")
        self.remote("agent-browser", "do=close-browser")
        self.apps("do=open", "app=" + probe)
        before = self.browse(probe, SITE + "/api/me")
        self.check("1a. signed out: the hidden tab gets 401", before.get("ok") and before["out"].get("status") == 401 and "not signed in" in str(before["out"].get("value")), before)
        typed, where = self.sign_in_visibly()
        self.check("1b. signed in in Relay's visible browser (form post)", "/account" in str(where.get("js")), where)
        self.apps("do=open", "app=" + probe)
        before_top = self.top()
        shared = self.browse(probe, SITE + "/api/me")
        self.check("2a. shared (default): the hidden tab reads the signed-in API", shared.get("ok") and shared["out"].get("status") == 200
                   and "hiddentab" in str(shared["out"].get("value")) and shared["out"].get("session") == "shared", shared)
        isolated = self.browse(probe, SITE + "/api/me", opts={"session": "isolated"})
        self.check("2b. isolated: the hidden tab does not get the session (401)", isolated.get("ok") and isolated["out"].get("status") == 401
                   and isolated["out"].get("session") == "isolated", isolated)
        f_shared = self.fetch(probe, SITE + "/api/me")
        f_isolated = self.fetch(probe, SITE + "/api/me", {"session": "isolated"})
        self.check("3. relay.fetch: shared by default (200), session: 'isolated' sends nothing (401)", f_shared.get("status") == 200 and f_isolated.get("status") == 401,
                   {"shared": f_shared, "isolated": f_isolated})
        bad = self.browse(probe, SITE + "/api/me", opts={"session": "private"})
        self.check("3b. an unknown session is bad_args", not bad.get("ok") and bad.get("code") == "bad_args", bad)

        # 4: a sign-in page in an isolated tab; nothing on screen moved meanwhile.
        login = self.browse(probe, SITE + "/account", opts={"session": "isolated", "timeout": 15000})
        self.check("4a. isolated + sign-in page: needs_person [login] with url, status, title, phase", not login.get("ok") and login.get("code") == "needs_person"
                   and "login" in (login.get("blockers") or []) and "/login" in str(login.get("url")) and login.get("status") == 200
                   and login.get("title") and login.get("phase") == "wait", login)
        after_top = self.top()
        self.check("4b. the hidden tabs never touched the visible screen", before_top == after_top and not after_top["personPage"], {"before": before_top, "after": after_top})
        account = self.browse(probe, SITE + "/account", fn="() => document.body.innerText.slice(0, 200)", opts={"waitFor": "#who, .account, h1"})
        self.check("4c. shared: the signed-in page itself", account.get("ok") and "/account" in account["out"].get("url", ""), account)

        # 5-7: site checks.
        t = self.browse(probe, SITE + "/challenge?clear_after=2&to=/dynamic", fn="() => document.querySelectorAll('li.item').length",
                        opts={"session": "isolated", "waitFor": "body[data-ready=\"1\"]", "timeout": 20000})
        self.check("5. a check that clears by itself in 2 s is waited out (waitFor)", t.get("ok") and t["out"].get("value") == 5, t)
        t = self.browse(probe, SITE + "/challenge?clear_after=2&to=/dynamic", fn="() => location.pathname", opts={"session": "isolated", "timeout": 20000})
        self.check("6. ... and without waitFor (fn runs on the page, not on the check)", t.get("ok") and t["out"].get("value") == "/dynamic", t)
        t = self.browse(probe, SITE + "/challenge?clear_after=0", fn="() => 1", opts={"session": "isolated", "waitFor": "body[data-ready=\"1\"]", "timeout": 25000})
        self.check("7. a check that never clears: needs_person [challenge] before the timeout, not wait_timeout", not t.get("ok") and t.get("code") == "needs_person"
                   and "challenge" in (t.get("blockers") or []) and t.get("status") == 403 and t.get("ms", 99999) < 15000, t)

        # 8: the app's log.
        self.js(probe, "await relay.log('probe line', {n: 1}); await relay.log.warn('probe warning'); return 1")
        log = self.command("app_log", {"app": probe, "last": 50}, timeout=30)
        entries = log.get("entries") or []
        kinds = {(e.get("kind"), e.get("code")) for e in entries}
        self.check("8. app_log has the helpers' outcomes and the app's relay.log lines", log.get("ok") and ("browse", "needs_person") in kinds and ("fetch", "http_401") in kinds
                   and any(e.get("kind") == "log" and e.get("text") == "probe line {\"n\":1}" for e in entries)
                   and any(e.get("level") == "warn" for e in entries) and not any("?" in str(e.get("url") or "") for e in entries),
                   {"count": log.get("count"), "kinds": sorted(map(str, kinds)), "error": log.get("error")})

        # 9: the debug tool on the signed-in page; the session cookie's value never appears.
        echo = self.fetch(probe, SITE + "/echo")
        secret = ""
        try:
            secret = json.loads(echo.get("text") or "{}").get("cookies", {}).get("relay_session", "")
        except ValueError:
            pass
        if not secret:
            full = self.js(probe, "const r = await relay.fetch(%s); return (await r.json()).cookies.relay_session || ''" % json.dumps(SITE + "/echo"))
            secret = full if isinstance(full, str) else ""
        dbg = self.command("app_browse_debug", {"app": probe, "url": SITE + "/account", "wait_for": "h1", "fn": "() => document.title", "timeout_ms": 20000}, timeout=60)
        image = dbg.pop("image_base64", None)
        if image:
            open(os.path.join(a.shots, "09-browse-debug.jpg"), "wb").write(base64.b64decode(image))
        report = dbg.get("report") or {}
        cookies = report.get("cookies") or {}
        raw = json.dumps(dbg)
        self.check("9a. app_browse_debug: report with outcome, status, title, timings, wait_for_matched, text, picture", dbg.get("ok") and report.get("outcome") == "ok"
                   and report.get("status") == 200 and report.get("title") and (report.get("timings") or {}).get("total_ms") and report.get("wait_for_matched") is True
                   and report.get("text") and image, {k: report.get(k) for k in ("outcome", "status", "title", "timings", "wait_for_matched", "value")})
        self.check("9b. app_browse_debug: cookie names and counts, never values", "relay_session" in ((cookies.get("before") or {}).get("names") or [])
                   and (cookies.get("before") or {}).get("count", 0) >= 1 and len(secret) >= 16 and secret not in raw, {"cookies": cookies, "secret_len": len(secret)})
        dbg2 = self.command("app_browse_debug", {"url": SITE + "/account", "session": "isolated", "timeout_ms": 10000, "screenshot": False}, timeout=40)
        r2 = dbg2.get("report") or {}
        self.check("9c. app_browse_debug isolated, no app: the sign-in page, needs_person [login], no cookies before", dbg2.get("ok") and r2.get("outcome") == "needs_person"
                   and "login" in (r2.get("blockers") or []) and r2.get("session") == "isolated" and ((r2.get("cookies") or {}).get("before") or {}).get("count") == 0, r2)

        # 9d: a page that prints and logs a readable cookie: the report shows [cookie], never the value.
        dbg3 = self.command("app_browse_debug", {"app": probe, "url": SITE + "/leak", "timeout_ms": 10000, "screenshot": False}, timeout=40)
        _, note = smoke.http(SITE, "", "GET", "/__last_note")
        value = note.get("value") or ""
        r3 = dbg3.get("report") or {}
        self.check("9d. a cookie value the page prints or logs is scrubbed ([cookie])", len(value) == 32 and value not in json.dumps(dbg3)
                   and "[cookie]" in str(r3.get("text")) and any("[cookie]" in str(c.get("text")) for c in r3.get("console") or [])
                   and "relay_note" in ((r3.get("cookies") or {}).get("after") or {}).get("names", []), {"text": r3.get("text"), "console": r3.get("console")})

        # 10: a snapshot that may browse: the page's relay.browse runs offscreen, and the picture has its result.
        snap = self.command("app_snapshot", {"app": probe, "path": "/#browse", "theme": "light", "browse": True, "browse_wait_ms": 15000}, timeout=90)
        image = snap.pop("image_base64", None)
        if image:
            open(os.path.join(a.shots, "10-probe-snapshot-browse.png"), "wb").write(base64.b64decode(image))
        page = snap.get("page") or {}
        native = page.get("native") or []
        self.check("10a. app_snapshot browse: true: the page's relay.browse ran offscreen (origin snapshot) and drew its result", snap.get("ok")
                   and any(n.get("kind") == "browse" and n.get("code") == "ok" and n.get("origin") == "snapshot" for n in native) and "items: 5" in str(page.get("text")),
                   {k: page.get(k) for k in ("native_wait_ms", "native", "text")})
        snap = self.command("app_snapshot", {"app": probe, "path": "/#browse", "theme": "light"}, timeout=60)
        snap.pop("image_base64", None)
        self.check("10b. without browse: true a snapshot still refuses relay.browse", "browse failed: snapshot" in str((snap.get("page") or {}).get("text")), (snap.get("page") or {}).get("text"))

        if a.no_internet:
            return
        # 11-13: the Ёлка widget, original and fixed, against the real page.
        original = os.path.join(HERE, "relay-hidden-tab-fixtures", "elka-original")
        fixed = os.path.join(HERE, "relay-hidden-tab-fixtures", "elka-fixed")
        elka, _ = self.push("new-year", original, "До Нового года")
        src = open(os.path.join(original, "tree.js")).read()
        reader = src[src.index("function readOffer(doc, href) {"):src.index("\n  function failureCode")].strip()
        dbg = self.command("app_browse_debug", {"app": elka, "url": OZON, "wait_for": reader, "fn": reader, "timeout_ms": 20000}, timeout=70)
        image = dbg.pop("image_base64", None)
        if image:
            open(os.path.join(a.shots, "11-elka-original-debug.jpg"), "wb").write(base64.b64decode(image))
        report = dbg.get("report") or {}
        self.check("11. original Ёлка parser via app_browse_debug: wait_timeout on a page that loaded (HTTP 200, the product)", report.get("outcome") == "wait_timeout"
                   and report.get("status") == 200 and "150" in str(report.get("title")) and report.get("wait_for_matched") is False,
                   {k: report.get(k) for k in ("outcome", "status", "title", "timings", "blockers", "message")})
        json.dump(report, open(os.path.join(a.shots, "11-elka-original-report.json"), "w"), ensure_ascii=False, indent=1)
        self.push("new-year", fixed, "До Нового года")
        self.apps("do=open", "app=" + elka)
        self.js(elka, "setTimeout(() => { location.href = 'relayapp://%s/tree.html#details'; }, 50); return 1" % elka)
        t0, seen, final = time.time(), [], None
        while time.time() - t0 < 45:
            v = self.js(elka, "const q = (s) => (document.querySelector(s) || {}).textContent || ''; return {status: q('#status'), diag: q('#diagnostics'), price: q('#price')}")
            if isinstance(v, dict):
                if not seen or seen[-1] != v:
                    seen.append(v)
                if v.get("status") in ("Цена проверена", "Не удалось проверить"):
                    final = v
                    break
            time.sleep(1.0)
        self.shot("12-elka-fixed-card")
        self.check("12a. fixed Ёлка: the card's refresh gets the price (HTTP or the hidden tab)", bool(final) and final.get("status") == "Цена проверена",
                   {"seconds": round(time.time() - t0, 1), "states": seen})
        fixed_src = open(os.path.join(fixed, "tree.js")).read()
        fixed_reader = fixed_src[fixed_src.index("function readOffer(doc, href) {"):fixed_src.index("\n  function failureCode")].strip()
        dbg = self.command("app_browse_debug", {"app": elka, "url": OZON, "wait_for": fixed_reader, "fn": fixed_reader, "timeout_ms": 25000}, timeout=70)
        dbg.pop("image_base64", None)
        report = dbg.get("report") or {}
        self.check("12b. fixed Ёлка parser in the hidden tab itself: a price", report.get("outcome") == "ok" and str(report.get("value") or "").isdigit()
                   and report.get("wait_for_matched") is True, {k: report.get(k) for k in ("outcome", "value", "status", "timings")})
        self.remote("apps", "do=close", "app=" + elka)
        snap = self.command("widget_snapshot", {"app": elka, "widget": "ozon-tree", "theme": "light", "browse": True}, timeout=120)
        image = snap.pop("image_base64", None)
        if image:
            open(os.path.join(a.shots, "13-elka-widget-snapshot-browse.png"), "wb").write(base64.b64decode(image))
        widgets = snap.get("widgets") or [{}]
        native = widgets[0].get("native") or []
        self.check("13. widget_snapshot browse: true: the widget's own refresh ran in the snapshot", snap.get("ok") and any(n.get("origin") == "snapshot" for n in native),
                   {"native": native, "native_wait_ms": widgets[0].get("native_wait_ms")})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid", required=True)
    ap.add_argument("--user", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--shots", required=True)
    ap.add_argument("--no-internet", action="store_true")
    a = ap.parse_args()
    run = Run(a)
    started = time.time()
    try:
        run.run()
    finally:
        passed = sum(1 for r in run.results if r["ok"])
        summary = {"passed": passed, "total": len(run.results), "seconds": round(time.time() - started, 1), "results": run.results}
        json.dump(summary, open(os.path.join(a.shots, "index.json"), "w"), ensure_ascii=False, indent=1)
        print(f"\n{passed}/{len(run.results)} passed in {summary['seconds']} s")
    sys.exit(0 if run.results and all(r["ok"] for r in run.results) else 1)


if __name__ == "__main__":
    main()
