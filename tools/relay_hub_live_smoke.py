#!/usr/bin/env python3
"""End-to-end check of live Hub cards (docs/relay-hub-live.md) on an iOS simulator with a debug build of Relay signed
in to mmdev (server plugin 0.16.6 with `hub_live`), without a model:

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \\
    tools/relay_hub_live_smoke.py --udid <sim> --user <person id> --channel <the bot's DM> --shots DIR

The bot pushes a widget-only app whose widgets report a card value (`relay.widget.card`) from relay.fetch, or say the
person is needed (an isolated relay.browse of a page that redirects to a sign-in), and posts three Hub cards: two bound
to those widgets (`live`), one static. Cases (PASS/FAIL; index.json in --shots):
  1  the server has hub_live; the bound cards carry `live` in the bot's list
  2  a run of the value card (debug op, trigger reveal) answers ok with the widget's fields; the server's fields and
     checked_at follow (the device's PUT), and the person's rev did not move (no unseen dot)
  3  a run of the account card answers needs_person [login]; the card keeps its value; nothing reaches the server
  4  the Hub band shows the stamp and the needs-you label (screenshot), the static card has neither
  5  the background participant (run in the foreground) checks a fresh bound card; a second run right away skips it
  6  the static card's fields are untouched
The session test site (tools/relay-agent-browser-testpage/session-server.py) is started on 127.0.0.1:8894 if needed.
"""
import argparse, base64, json, os, socket, subprocess, sys, time, urllib.error, urllib.request
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS / "hermes-relay-browser"))
from relay_browser import hub as hub_tools  # noqa: E402

PLUGIN = "/plugins/org.relaychat.browser"
SITE = "http://127.0.0.1:8894"
APP_SLUG = "hub-live-smoke"

WIDGET_VALUE = """<!doctype html><meta charset=utf-8><style>body{margin:0;font:600 22px -apple-system;color:var(--relay-text)}</style>
<div id=v>…</div><script>
async function refresh() {
  try {
    const r = await relay.fetch(%(site)s + '/echo');
    const t = new Date();
    const value = String(t.getHours()).padStart(2, '0') + ':' + String(t.getMinutes()).padStart(2, '0') + ':' + String(t.getSeconds()).padStart(2, '0');
    document.getElementById('v').textContent = value;
    localStorage.setItem('last', value);
    relay.widget.card && relay.widget.card({value: value, unit: 'run', tone: r.ok ? 'ok' : 'warn'});
  } catch (e) {
    document.getElementById('v').textContent = 'fetch failed: ' + e.code;
  }
  relay.widget.ready();
}
refresh();
relay.widget.onRefresh(refresh);
</script>""" % {"site": json.dumps(SITE)}

WIDGET_ACCOUNT = """<!doctype html><meta charset=utf-8><div id=v>…</div><script>
async function refresh() {
  const cached = localStorage.getItem('balance') || '12';
  try {
    const v = await relay.browse(%(site)s + '/account', () => document.body.innerText.slice(0, 40), {interactive: false, session: 'isolated', timeout: 15000});
    relay.widget.card && relay.widget.card({value: v, unit: 'acct'});
  } catch (e) {
    // A failure branch that re-sends the cached value: the card must not take it as a check.
    relay.widget.card && relay.widget.card({value: cached, unit: 'acct'});
  }
  relay.widget.ready();
}
refresh();
</script>""" % {"site": json.dumps(SITE)}

MANIFEST = {"page": False, "widgets": [
    {"id": "value", "name": "Value", "entry": "value.html", "sizes": ["s"], "default": "s"},
    {"id": "account", "name": "Account", "entry": "account.html", "sizes": ["s"], "default": "s"},
]}


def http(base, token, method, path, body=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base.rstrip("/") + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read() or b"{}"
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"raw": raw[:300].decode(errors="replace")}
    except Exception as e:  # noqa: BLE001
        return 0, {"error": "request_failed", "detail": str(e)[:200]}


class Run:
    def __init__(self, a):
        self.a = a
        self.base, self.token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
        self.results = []
        self.shots = Path(a.shots)
        self.shots.mkdir(parents=True, exist_ok=True)
        self.n = 0
        status, me = http(self.base, self.token, "GET", "/api/v4/users/me")
        self.bot = me.get("id", "")

    def plugin(self, method, path, body=None):
        return http(self.base, self.token, method, PLUGIN + path, body)

    def remote(self, group, *args, timeout="60"):
        out = subprocess.run([sys.executable, str(TOOLS / "relay-remote.py"), self.a.udid, group, *args], capture_output=True, text=True,
                             env=dict(os.environ, RELAY_REMOTE_TIMEOUT=timeout))
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"error": (out.stderr.strip() or out.stdout.strip())[:300]}
        extra = result.get("extra", {}) or {}
        if not result.get("ok"):
            extra["error"] = result.get("error")
        return extra

    def live(self, *args, timeout="90"):
        return (self.remote("nav", "do=hub-live", *args, timeout=timeout) or {}).get("hubLive", {})

    def check(self, label, ok, detail=""):
        self.results.append({"check": label, "ok": bool(ok), "detail": detail if isinstance(detail, str) else json.dumps(detail, ensure_ascii=False)[:1500]})
        print(("PASS " if ok else "FAIL ") + label + ("" if ok else "\n     " + self.results[-1]["detail"]), flush=True)

    def shot(self, name):
        self.n += 1
        path = self.shots / f"{self.n:02d}-{name}.png"
        subprocess.run(["xcrun", "simctl", "io", self.a.udid, "screenshot", str(path)], capture_output=True)
        return str(path)

    def ensure_site(self):
        with socket.socket() as s:
            if s.connect_ex(("127.0.0.1", 8894)) == 0:
                return
        subprocess.Popen([sys.executable, str(TOOLS / "relay-agent-browser-testpage/session-server.py"), "--port", "8894"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(1.0)

    def push_app(self):
        files = {"relay.json": json.dumps(MANIFEST), "value.html": WIDGET_VALUE, "account.html": WIDGET_ACCOUNT}
        encoded = {k: base64.b64encode(v.encode()).decode() for k, v in files.items()}
        status, apps = self.plugin("GET", "/v1/apps?user_id=" + self.a.user)
        listed = apps.get("apps") if isinstance(apps, dict) else apps
        app = next((x for x in listed or [] if x.get("slug") == APP_SLUG or x.get("id") == APP_SLUG), None)
        if app is None:
            status, app = self.plugin("POST", "/v1/apps", {"user_id": self.a.user, "channel_id": self.a.channel, "slug": APP_SLUG, "name": "Hub live smoke", "icon": "", "color": ""})
        status, pushed = self.plugin("POST", f"/v1/apps/{app['id']}/versions", {"files": encoded, "message": "hub live smoke"})
        self.remote("apps", "do=pull")
        time.sleep(2.0)
        return app["id"], status

    def post_card(self, slug, title, fields, live=None):
        body = {"user_id": self.a.user, "channel_id": self.a.channel, "slug": slug, "title": title, "template": "stat",
                "fields": dict(fields, title=title), "html": hub_tools.render_template("stat"), "size": "s", "sizes": ["s", "m"]}
        if live:
            body["live"] = live
        return self.plugin("POST", "/v1/hub/widgets", body)

    def bot_hub(self):
        status, out = self.plugin("GET", f"/v1/hub?user_id={self.a.user}&channel_id={self.a.channel}")
        return {w.get("slug"): w for w in (out.get("widgets") or [])}

    def card(self, state, slug):
        for w in state.get("hub") or []:
            if w.get("slug") == slug:
                return w
        return {}

    def main(self):
        a = self.a
        self.ensure_site()
        status, config = self.plugin("GET", "/v2/config")
        self.check("1a server has hub_live", "hub_live" in (config.get("features") or []), config.get("features"))
        app, pushed = self.push_app()
        self.check("1b app pushed", pushed == 200 and bool(app), pushed)
        for slug in ("live-value", "live-account", "live-bg", "static"):
            self.plugin("DELETE", f"/v1/hub/widgets/{slug}?user_id={a.user}&channel_id={a.channel}")
        s1, w1 = self.post_card("live-value", "Smoke value", {"value": "—"}, {"app": app, "widget": "value", "every": 300})
        s2, w2 = self.post_card("live-account", "Smoke account", {"value": "7", "unit": "acct"}, {"app": app, "widget": "account"})
        s3, w3 = self.post_card("static", "Smoke static", {"value": "42", "unit": "static"})
        listed = self.bot_hub()
        self.check("1c bound cards carry live", s1 == 200 and s2 == 200 and s3 == 200 and (listed.get("live-value") or {}).get("live", {}).get("widget") == "value" and "live" not in (listed.get("static") or {}), {"post": [s1, w1, s2, w2, s3], "listed": listed})
        self.remote("hub", "do=state")
        time.sleep(3.0)
        rev_before = (self.remote("hub", "do=state").get("rev"))

        run = self.live("op=run", f"id={self.bot}.live-value", "trigger=reveal")
        outcome = run.get("outcome") or {}
        fields = json.loads(outcome.get("fields") or "{}") if isinstance(outcome.get("fields"), str) else (outcome.get("fields") or {})
        self.check("2a value run ok with the widget's fields", outcome.get("status") == "ok" and fields.get("unit") == "run" and ":" in str(fields.get("value")), run)
        time.sleep(2.5)
        server = self.bot_hub().get("live-value") or {}
        self.check("2b server took the fields and checked_at", (server.get("fields") or {}).get("value") == fields.get("value") and bool(server.get("checked_at")), server)
        rev_after = self.remote("hub", "do=state").get("rev")
        self.check("2c no rev move (no unseen dot)", rev_before == rev_after, {"before": rev_before, "after": rev_after})

        run = self.live("op=run", f"id={self.bot}.live-account", "trigger=reveal")
        outcome = run.get("outcome") or {}
        self.check("3a account run needs the person [login]", outcome.get("status") == "needs_person" and "login" in (outcome.get("blockers") or []), run)
        card = self.card(run, "live-account")
        self.check("3b the card keeps its value, the status is local", (card.get("live") or {}).get("status") == "needs_person" and json.loads(card.get("fields") or "{}").get("value") == "7", card)
        server = self.bot_hub().get("live-account") or {}
        self.check("3c nothing reached the server", not server.get("checked_at") and (server.get("fields") or {}).get("value") == "7", server)

        self.remote("nav", "do=hub-open")
        time.sleep(2.0)
        path = self.shot("hub-band")
        self.check("4 band screenshot taken (stamp on the value card, ⚠ sign in on the account card)", os.path.exists(path), path)

        s4, w4 = self.post_card("live-bg", "Smoke background", {"value": "—"}, {"app": app, "widget": "value", "every": 300})
        time.sleep(3.0)
        bg = self.live("op=background", "budget=25", timeout="60")
        self.check("5a background participant checked the fresh card", (bg.get("background_ran") or 0) >= 1 and bool((self.bot_hub().get("live-bg") or {}).get("checked_at")), bg)
        again = self.live("op=background", "budget=25", timeout="60")
        self.check("5b a second background run right away skips it", (again.get("background_ran") or 0) == 0, again)

        static = self.bot_hub().get("static") or {}
        self.check("6 static card untouched", (static.get("fields") or {}).get("value") == "42" and not static.get("checked_at"), static)

        (self.shots / "index.json").write_text(json.dumps(self.results, ensure_ascii=False, indent=2))
        failed = [r for r in self.results if not r["ok"]]
        print(f"{len(self.results) - len(failed)}/{len(self.results)} passed")
        return 1 if failed else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid", required=True)
    ap.add_argument("--user", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--shots", required=True)
    sys.exit(Run(ap.parse_args()).main())


if __name__ == "__main__":
    main()
