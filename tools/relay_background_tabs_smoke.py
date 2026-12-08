#!/usr/bin/env python3
"""End-to-end check of background tabs (`relay.background`, docs/relay-background-tabs.md) on a simulator with a debug
build of Relay signed in to mmdev, without a model:

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \\
    tools/relay_background_tabs_smoke.py --udid <sim> --user <person id> --channel <DM id> --shots DIR

It serves a test page on 127.0.0.1:8896 (an <audio> element looping a quiet tone, with Media Session metadata).
Cases (each prints PASS/FAIL; index.json in --shots):
  1  an app whose relay.json declares background: ["audio"] opens a tab and starts it playing (WebKit's media state)
  2  the app's screen closes: the tab keeps playing, the indicator shows it
  3  pause / play from Relay (the indicator's path) and from the app (relay.background.media); status from the app
  4  eval in the tab; relayTab.post from the isolated world reaches the app as a relay:background message
  5  a tab without audio stays silent (media suspended, AudioContext refused)
  6  limits (2 per app); an app without the declaration gets not_declared
  7  Stop (the person) closes the tab and the app hears closed/person; deleting the app closes its tabs
"""
import argparse, base64, importlib.util, json, math, os, struct, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = 8896
SITE = "http://127.0.0.1:%d" % PORT

spec = importlib.util.spec_from_file_location("smoke", os.path.join(HERE, "relay-agent-browser-smoke.py"))
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)


def tone_wav(seconds=4.0, rate=22050, freq=440.0, amplitude=60):
    """A quiet sine (amplitude 60 of 32767): WebKit counts it as playing media; nobody near the Mac hears much."""
    n = int(seconds * rate)
    frames = b"".join(struct.pack("<h", int(amplitude * math.sin(2 * math.pi * freq * i / rate))) for i in range(n))
    return b"RIFF" + struct.pack("<I", 36 + len(frames)) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16) + b"data" + struct.pack("<I", len(frames)) + frames


PAGE = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Background Tab Player</title></head><body><h1>Player</h1><audio id="a" loop src="/tone.wav"></audio>
<script>
const a = document.getElementById('a');
a.addEventListener('playing', () => {
  if (navigator.mediaSession) {
    navigator.mediaSession.metadata = new MediaMetadata({title: 'Smoke Tone', artist: 'Relay', album: 'Tests'});
    navigator.mediaSession.setActionHandler('play', () => a.play());
    navigator.mediaSession.setActionHandler('pause', () => a.pause());
    navigator.mediaSession.setActionHandler('nexttrack', () => { a.currentTime = 0; document.title = 'next'; });
  }
});
</script></body></html>"""

APP = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Background Tab Probe</title></head><body><h1>Background Tab Probe</h1><p id="out">ready</p>
<script>
window.__events = [];
if (window.relay && relay.background) relay.background.on((e) => window.__events.push(e));
</script></body></html>"""


class Handler(BaseHTTPRequestHandler):
    WAV = tone_wav()

    def do_GET(self):
        if self.path.startswith("/tone.wav"):
            body, kind = Handler.WAV, "audio/wav"
        elif self.path.startswith("/audio"):
            body, kind = PAGE.encode(), "text/html; charset=utf-8"
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Accept-Ranges", "none")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class Run:
    def __init__(self, a):
        self.a = a
        self.base, self.token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
        self.results = []
        os.makedirs(a.shots, exist_ok=True)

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

    def bg(self, *args):
        return self.remote("bgtabs", *args)

    def js(self, app, code, timeout="90"):
        out = self.apps("do=js", "app=" + app, "code=" + code, timeout=timeout)
        return out.get("value") if "value" in out else {"_error": out.get("error")}

    def call(self, app, expr):
        """`expr` (an awaited relay.background call) in the app's page: {ok, out} or {ok: false, code, message}."""
        code = ("try { const out = await %s; return {ok: true, out: out === undefined ? null : out}; }"
                " catch (e) { return {ok: false, code: e.code, message: e.message}; }") % expr
        return self.js(app, code)

    def check(self, label, ok, detail=""):
        self.results.append({"check": label, "ok": bool(ok), "detail": detail if isinstance(detail, str) else json.dumps(detail, ensure_ascii=False)[:1500]})
        print(("PASS " if ok else "FAIL ") + label + ("" if ok else "\n     " + self.results[-1]["detail"]))

    def shot(self, name):
        path = os.path.join(self.a.shots, name + ".png")
        subprocess.run(["xcrun", "simctl", "io", self.a.udid, "screenshot", path], capture_output=True)
        return path

    def plugin(self, method, path, body=None):
        # The MacBook reaches mmdev through a forwarded port that sometimes resets a connection: try again.
        for _ in range(5):
            status, out = smoke.http(self.base, self.token, method, "/plugins/org.relaychat.browser" + path, body)
            if status != 0:
                return status, out
            time.sleep(1.5)
        return status, out

    def push(self, slug, name, files):
        encoded = {k: base64.b64encode(v.encode()).decode() for k, v in files.items()}
        for _ in range(10):
            status, apps = self.plugin("GET", "/v1/apps?user_id=" + self.a.user)
            if status == 200:
                break
            print("waiting for mmdev (%s)" % status)
            time.sleep(2.0)
        listed = apps.get("apps") if isinstance(apps, dict) else apps
        app = next((x for x in listed or [] if x.get("slug") == slug or x.get("id") == slug), None)
        if app is None:
            status, app = self.plugin("POST", "/v1/apps", {"user_id": self.a.user, "channel_id": self.a.channel, "slug": slug, "name": name, "icon": "🎵", "color": "#e0457b"})
            if "id" not in (app or {}):
                raise SystemExit("could not make app %s: %s %s" % (slug, status, app))
        status, pushed = self.plugin("POST", f"/v1/apps/{app['id']}/versions", {"files": encoded, "message": "background tabs smoke"})
        if status >= 300:
            print("push failed", status, pushed)
        self.apps("do=pull")
        time.sleep(1.0)
        return app["id"]

    def tab(self, app, name):
        state = self.bg("do=state")
        tabs = ((state.get("background") or {}).get("tabs")) or []
        return next((t for t in tabs if t.get("app") == app and t.get("name") == name), None), state

    def wait_state(self, app, name, want, seconds=12.0):
        deadline = time.time() + seconds
        tab, state = None, {}
        while time.time() < deadline:
            self.bg("do=tick")
            tab, state = self.tab(app, name)
            if tab and tab.get("state") == want:
                return tab, state
            time.sleep(1.0)
        return tab, state

    def run(self):
        server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        app = self.push("bg-tabs-probe", "Background Probe", {"index.html": APP, "relay.json": json.dumps({"background": ["audio"]})})
        other = self.push("bg-tabs-undeclared", "Background Undeclared", {"index.html": APP})
        self.bg("do=stop-all")
        self.apps("do=tab")
        opened = self.apps("do=open", "app=" + app)
        self.check("0. the probe app opens", not opened.get("error"), opened)

        # 1: open + play.
        play = "() => { document.getElementById('a').play(); return true; }"
        r = self.call(app, "relay.background.open('player', %s, {capabilities: ['audio'], label: 'Smoke Player', waitFor: 'audio', fn: %s})" % (json.dumps(SITE + "/audio"), play))
        self.check("1a. open with audio answers ok with the tab", r.get("ok") and (r.get("out") or {}).get("tab", {}).get("name") == "player" and (r.get("out") or {}).get("value") is True, r)
        tab, state = self.wait_state(app, "player", "playing")
        self.check("1b. WebKit says the tab plays", tab and tab.get("state") == "playing" and (tab.get("media") or {}).get("playing") is True, tab or state)
        self.check("1c. the keep-alive is on while it plays", (state.get("host") or {}).get("keepAliveWanted") is True, state.get("host"))

        # 2: the app's screen closes; the tab plays on; the indicator shows it.
        self.apps("do=close", "app=" + app)
        time.sleep(4.0)
        tab, state = self.wait_state(app, "player", "playing", seconds=6.0)
        host = state.get("host") or {}
        self.check("2a. the app closed: still playing", tab and tab.get("state") == "playing", tab or state)
        self.check("2b. the indicator shows it", host.get("indicator") is True and "Playing" in str(host.get("capsule")) and "Smoke" in str(host.get("capsule")), host)
        self.shot("01-indicator-playing")

        # 3: pause/play from Relay, then from the app.
        self.bg("do=media", "app=" + app, "name=player", "op=pause")
        tab, _ = self.wait_state(app, "player", "paused", seconds=8.0)
        self.check("3a. pause from Relay (the indicator's path)", tab and tab.get("state") == "paused", tab)
        self.apps("do=open", "app=" + app)
        status = self.call(app, "relay.background.status('player')")
        self.check("3b. the app reattaches by name: status", status.get("ok") and (status.get("out") or {}).get("state") == "paused"
                   and ((status.get("out") or {}).get("media") or {}).get("title") == "Smoke Tone", status)
        r = self.call(app, "relay.background.media('player', 'play')")
        tab, _ = self.wait_state(app, "player", "playing", seconds=8.0)
        self.check("3c. play from the app (relay.background.media)", r.get("ok") and tab and tab.get("state") == "playing", {"call": r, "tab": tab})

        # 4: eval; relayTab.post from the isolated world.
        r = self.call(app, "relay.background.eval('player', () => document.querySelector('h1').textContent)")
        self.check("4a. eval in the tab", r.get("ok") and r.get("out") == "Player", r)
        r = self.call(app, "relay.background.eval('player', () => relayTab.post({n: 42}), {world: 'isolated'})")
        time.sleep(1.5)
        events = self.js(app, "return window.__events.filter((e) => e.kind === 'message').map((e) => e.data)")
        status = self.call(app, "relay.background.status('player')")
        self.check("4b. relayTab.post reaches the app (event and last_message)", r.get("ok") and isinstance(events, list) and {"n": 42} in events
                   and (status.get("out") or {}).get("last_message") == {"n": 42}, {"post": r, "events": events, "status": status})

        # 5: a tab without audio stays silent.
        r = self.call(app, "relay.background.open('quiet', %s, {waitFor: 'audio', fn: () => { const a = document.getElementById('a'); return a.play().then(() => 'played', (e) => e.name); }})" % json.dumps(SITE + "/audio"))
        time.sleep(2.0)
        audible = self.call(app, "relay.background.eval('quiet', () => document.getElementById('a').paused)")
        ctx = self.call(app, "relay.background.eval('quiet', () => { try { new AudioContext(); return 'made'; } catch (e) { return e.name; } })")
        self.check("5. a tab without audio is silent (its media does not play, AudioContext refused)", r.get("ok") and audible.get("out") is True
                   and ctx.get("out") == "NotAllowedError", {"open": r, "paused": audible, "ctx": ctx})

        # 6: limits and the declaration.
        r = self.call(app, "relay.background.open('third', %s)" % json.dumps(SITE + "/audio"))
        self.check("6a. a third tab of one app: limit", not r.get("ok") and r.get("code") == "limit", r)
        self.apps("do=open", "app=" + other)
        r = self.call(other, "relay.background.open('player', %s, {capabilities: ['audio']})" % json.dumps(SITE + "/audio"))
        self.check("6b. audio without relay.json background: not_declared", not r.get("ok") and r.get("code") == "not_declared", r)
        self.apps("do=close", "app=" + other)

        # 7: Stop and deletion.
        self.apps("do=open", "app=" + app)
        self.js(app, "window.__events = []; return 1")
        self.bg("do=stop", "app=" + app, "name=player")
        time.sleep(1.0)
        events = self.js(app, "return window.__events.filter((e) => e.kind === 'closed').map((e) => e.name + ':' + e.reason)")
        tab, state = self.tab(app, "player")
        self.check("7a. Stop closes the tab; the app hears closed/person", tab is None and isinstance(events, list) and "player:person" in events, {"events": events, "tab": tab})
        self.shot("02-after-stop")
        self.apps("do=close", "app=" + app)
        deleted = self.apps("do=delete", "app=" + app)
        time.sleep(1.0)
        tab, state = self.tab(app, "quiet")
        self.check("7b. deleting the app closes its tabs", tab is None and not deleted.get("error"), {"deleted": deleted, "tabs": (state.get("background") or {}).get("tabs")})
        host = state.get("host") or {}
        self.check("7c. no tab left: no indicator, keep-alive off", not (state.get("background") or {}).get("tabs") and host.get("indicator") is False, host)

        server.shutdown()
        passed = sum(1 for r in self.results if r["ok"])
        with open(os.path.join(self.a.shots, "index.json"), "w") as f:
            json.dump(self.results, f, ensure_ascii=False, indent=1)
        print("RESULT %d/%d passed" % (passed, len(self.results)))
        return 0 if passed == len(self.results) else 1


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--udid", required=True)
    p.add_argument("--user", required=True)
    p.add_argument("--channel", required=True)
    p.add_argument("--shots", required=True)
    sys.exit(Run(p.parse_args()).run())


if __name__ == "__main__":
    main()
