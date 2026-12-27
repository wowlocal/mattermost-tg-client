#!/usr/bin/env python3
"""Smoke for the 2026-12-07 demo bugs (iOS), on a simulator through the debug remote (tools/relay-remote.py) and
mmdev's REST API, as the dev bot (`agent-browser`, the relaybrowser profile's bot). Hermes is never involved: the bot's
posts are made through the API and the bot's own posts never reach its gateway.

  app-update  A bot pushes a new version of an app with a widget (`relay_app_push`): the Apps drawer shows the new
              version within seconds, after it is reopened and while it is open; the Apps tab too. 2026-12-07: the DHL
              and Roveband tiles kept the old version until Relay was relaunched.
  topics      A bot forum DM reopens in the topic the person was last in, and in "New Chat" when they were last there.
              2026-12-07: it always reopened in "New Chat", so a follow-up became a new topic by mistake.
  slash       `/approve` in a bot's DM goes out as a message (no "Unknown Command" dialog), in the topic it was typed
              in; a real server command (`/away`, `/online`) still runs there.

  RELAY_DEMO_BOT_TOKEN=<bot token> tools/relay_demo_fixes_smoke.py --udid <sim> --person carol --shots <dir> \\
      [--cases app-update,topics,slash] [--base http://127.0.0.1:8065] [--axe <AXe binary>]

The person must be signed in on the simulator (made the primary account here). Writes checks.json to --shots; exit
status 1 when a check fails. The pushed app and the bot's topic posts are deleted at the end.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

TOOLS = os.path.dirname(os.path.abspath(__file__))
APP_SLUG = "demofix-version"
WIDGET = "ver"


def http(base, token, method, path, body=None, prefix="/api/v4"):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(base + prefix + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raise RuntimeError("%s %s -> %s %s" % (method, path, e.code, e.read()[:200]))


class Smoke:
    def __init__(self, a):
        self.a = a
        self.token = os.environ.get("RELAY_DEMO_BOT_TOKEN", "").strip()
        if not self.token:
            sys.exit("RELAY_DEMO_BOT_TOKEN is not set")
        self.checks = []
        os.makedirs(a.shots, exist_ok=True)
        self.shot_index = 0
        self.bot = http(a.base, self.token, "GET", "/users/me")
        self.person = http(a.base, self.token, "GET", "/users/username/" + a.person)
        self.dm = http(a.base, self.token, "POST", "/channels/direct", [self.bot["id"], self.person["id"]])
        self.cleanup_posts = []
        self.app_id = None

    # The app.

    def remote(self, *args, timeout=25):
        env = dict(os.environ, RELAY_REMOTE_TIMEOUT=str(timeout))
        out = subprocess.run([sys.executable, os.path.join(TOOLS, "relay-remote.py"), self.a.udid, *args], capture_output=True, text=True, env=env)
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"ok": False, "error": (out.stdout[-300:] + out.stderr[-300:]).strip(), "extra": {}, "state": {}}
        result.setdefault("extra", {})
        return result

    def nav(self, what, **kw):
        return self.remote("nav", "do=" + what, *["%s=%s" % (k, v) for k, v in kw.items()])

    def drawer(self):
        return self.nav("drawer-state").get("extra", {}).get("drawer", {})

    def shot(self, name):
        self.shot_index += 1
        path = os.path.join(self.a.shots, "%02d-%s.png" % (self.shot_index, name))
        subprocess.run(["xcrun", "simctl", "io", self.a.udid, "screenshot", path], capture_output=True)
        print("  shot:", os.path.basename(path))
        return path

    def screen_text(self, name):
        """The screen's text (OCR, tools/relay-ocr.swift), and the screenshot it was read from."""
        path = self.shot(name)
        binary = os.path.join(tempfile.gettempdir(), "relay-demo-ocr")
        source = os.path.join(TOOLS, "relay-ocr.swift")
        if not os.path.exists(binary) or os.path.getmtime(binary) < os.path.getmtime(source):
            subprocess.run(["xcrun", "swiftc", "-O", "-o", binary, source], check=True, stdout=subprocess.DEVNULL)
        out = subprocess.run([binary, path, "3"], capture_output=True, text=True)
        try:
            return " | ".join(t["text"] for t in json.loads(out.stdout))
        except ValueError:
            return ""

    def check(self, name, ok, detail=""):
        self.checks.append({"check": name, "ok": bool(ok), "detail": detail})
        print("  %s %s %s" % ("PASS" if ok else "FAIL", name, detail))
        return ok

    def wait(self, predicate, timeout, step=1.0):
        deadline = time.time() + timeout
        value = None
        while time.time() < deadline:
            value = predicate()
            if value:
                return value
            time.sleep(step)
        return value

    # app-update

    def push_version(self, n):
        work = tempfile.mkdtemp(prefix="relay-demofix-")
        folder = os.path.join(work, APP_SLUG)
        os.makedirs(folder)
        with open(os.path.join(folder, "lab.json"), "w") as f:
            json.dump({"name": "Demo Fix Version", "icon": "🔁", "color": "#2a7ab8", "bot": "Lab Bot"}, f)
        with open(os.path.join(folder, "relay.json"), "w") as f:
            json.dump({"widgets": [{"id": WIDGET, "name": "Version", "entry": "w.html", "sizes": ["m"], "default": "m"}]}, f)
        style = "html,body{margin:0;height:100%;background:transparent;font:700 34px -apple-system;color:#fff;display:flex;align-items:center;justify-content:center}"
        with open(os.path.join(folder, "w.html"), "w") as f:
            f.write("<!doctype html><meta name=viewport content='width=device-width'><style>%s</style><body>BUILD V%d</body>" % (style, n))
        with open(os.path.join(folder, "index.html"), "w") as f:
            f.write("<!doctype html><meta name=viewport content='width=device-width'><body style='font:24px -apple-system'>APP BUILD V%d</body>" % n)
        out = subprocess.run([sys.executable, os.path.join(TOOLS, "relay-lab-push.py"), "--user", self.person["id"], folder], capture_output=True, text=True,
                             env=dict(os.environ, RELAY_BROWSER_MM_URL=self.a.base, RELAY_BROWSER_MM_TOKEN=self.token))
        shutil.rmtree(work, ignore_errors=True)
        line = next((l for l in out.stdout.splitlines() if ": version" in l), None)
        if line:
            self.app_id = line.split(":")[0].strip()
        print("  pushed v%d: %s" % (n, (line or (out.stdout + out.stderr)[-200:]).strip()))
        return line is not None

    def drawer_tile(self):
        key = "widget:%s/%s" % (self.app_id, WIDGET)
        return next((t for t in self.drawer().get("tiles", []) if t.get("key") == key), None)

    def drawer_shows(self, n, name, timeout=20):
        """Waits until the drawer's tile has a fresh picture and the screen reads `BUILD V<n>`."""
        text = ""

        def ready():
            nonlocal text
            tile = self.drawer_tile()
            if not tile or not tile.get("picture") or tile.get("pictureStale"):
                return None
            text = self.screen_text(name)
            return "BUILD V%d" % n in text.upper().replace("  ", " ")
        ok = self.wait(ready, timeout, step=2.0)
        return bool(ok), text

    def case_app_update(self):
        print("app-update")
        if not self.check("app-update.pushed-v1", self.push_version(1)):
            return
        self.remote("apps", "do=pull")
        time.sleep(4)
        # On the Apps tab, first: the drawer's Top widgets follow the tab's order.
        self.nav("tab", name="apps")
        time.sleep(1.5)
        self.remote("apps", "do=move", "app=" + self.app_id, "widget=" + WIDGET, "to=0")
        time.sleep(2.0)
        self.nav("tab", name="chats")
        time.sleep(1.0)
        self.nav("drawer-open")
        ok, text = self.drawer_shows(1, "drawer-v1")
        self.check("app-update.drawer-v1", ok, text[:160])
        self.nav("drawer-close")
        time.sleep(1.5)
        # A push while the drawer is closed (the demo: the bot fixed the app, the person opened the drawer again).
        self.check("app-update.pushed-v2", self.push_version(2))
        time.sleep(6)
        self.nav("drawer-open")
        ok, text = self.drawer_shows(2, "drawer-v2-reopened")
        self.check("app-update.drawer-reopened-shows-v2", ok, text[:160])
        # A push while the drawer is open.
        self.check("app-update.pushed-v3", self.push_version(3))
        ok, text = self.drawer_shows(3, "drawer-v3-open", timeout=25)
        self.check("app-update.open-drawer-shows-v3", ok, "appChanges %s; %s" % (self.drawer().get("appChanges"), text[:120]))
        self.nav("drawer-close")
        time.sleep(1.5)
        # The Apps tab.
        self.nav("tab", name="apps")
        ok = self.wait(lambda: "BUILD V3" in self.screen_text("tab-v3").upper(), 20, step=2.0)
        self.check("app-update.tab-shows-v3", ok)
        self.nav("tab", name="chats")

    # topics

    def bot_post(self, message, root_id=""):
        post = http(self.a.base, self.token, "POST", "/posts", {"channel_id": self.dm["id"], "message": message, "root_id": root_id})
        self.cleanup_posts.append(post["id"])
        return post

    def visible(self):
        return self.remote("visible").get("extra", {}) or self.remote("state").get("state", {}).get("chat", {})

    def location(self):
        result = self.remote("visible")
        chat = result.get("state", {}).get("chat") or result.get("extra") or {}
        return chat.get("location")

    def open_dm(self):
        r = self.remote("chat", "query=" + self.dm["id"])
        if not r.get("ok"):
            r = self.remote("chat", "query=" + self.bot["username"])
        time.sleep(1.5)
        return r.get("ok")

    def case_topics(self):
        print("topics")
        stamp = time.strftime("%H%M%S")
        for label in ("A", "B"):
            root = self.bot_post("demo-fixes topic %s %s" % (label, stamp))
            self.bot_post("demo-fixes reply %s %s" % (label, stamp), root_id=root["id"])
        time.sleep(3)
        self.remote("back")
        self.remote("back")
        if not self.check("topics.dm-opens", self.open_dm()):
            return
        start = self.location()
        print("  opened at location %s" % start)
        r = self.remote("topic", "index=1")
        time.sleep(1.0)
        topic = self.location()
        if not self.check("topics.switched-to-topic", topic not in (None, 0), "location %s (%s)" % (topic, r.get("error") or r.get("extra", {}).get("topics"))):
            return
        self.shot("topic-selected")
        self.remote("back")
        time.sleep(1.0)
        self.open_dm()
        again = self.location()
        self.shot("dm-reopened")
        self.check("topics.reopens-in-last-topic", again == topic, "reopened at %s, was in %s" % (again, topic))
        # New Chat is remembered as well.
        self.remote("topic", "thread=0")
        time.sleep(1.0)
        self.remote("back")
        time.sleep(1.0)
        self.open_dm()
        self.check("topics.reopens-in-new-chat", self.location() in (0, None), "reopened at %s" % self.location())
        self.shot("dm-reopened-new-chat")

    # slash

    def person_posts_since(self, since):
        posts = http(self.a.base, self.token, "GET", "/channels/%s/posts?since=%d" % (self.dm["id"], since))
        return [p for p in posts.get("posts", {}).values() if p.get("user_id") == self.person["id"]]

    def status(self):
        return http(self.a.base, self.token, "GET", "/users/%s/status" % self.person["id"]).get("status")

    def case_slash(self):
        print("slash")
        self.remote("back")
        self.remote("back")
        if not self.check("slash.dm-opens", self.open_dm()):
            return
        self.remote("topic", "thread=0")
        time.sleep(1.0)
        since = int(time.time() * 1000) - 1000
        self.remote("send", "text=/approve")
        time.sleep(2.0)
        text = self.screen_text("slash-approve")
        self.check("slash.no-unknown-command-dialog", "unknown command" not in text.lower(), text[:160])
        posts = self.wait(lambda: [p for p in self.person_posts_since(since) if p.get("message") == "/approve"], 10)
        self.check("slash.approve-posted", bool(posts), "posts %s" % [(p.get("message"), p.get("root_id")) for p in (posts or [])])
        if posts:
            self.cleanup_posts.extend(p["id"] for p in posts)
        if "unknown command" in text.lower():
            self.remote("dismiss-alerts")
        # In a topic: a reply in that topic.
        r = self.remote("topic", "index=0")
        time.sleep(1.0)
        topic_root = None
        since = int(time.time() * 1000) - 1000
        self.remote("send", "text=/approve")
        posts = self.wait(lambda: [p for p in self.person_posts_since(since) if p.get("message") == "/approve"], 10)
        if posts:
            topic_root = posts[0].get("root_id")
            self.cleanup_posts.extend(p["id"] for p in posts)
        self.check("slash.approve-in-topic-is-a-reply", bool(topic_root), "root_id %r" % topic_root)
        # A real command still runs in the bot's DM.
        before = self.status()
        self.remote("send", "text=/away")
        away = self.wait(lambda: self.status() == "away", 10)
        self.remote("send", "text=/online")
        online = self.wait(lambda: self.status() == "online", 10)
        self.check("slash.server-commands-still-run", away and online, "status before %s, after /away %s" % (before, "away" if away else self.status()))
        if before in ("dnd", "away", "offline"):
            # The person's status as it was.
            self.remote("send", "text=/" + before)
            self.wait(lambda: self.status() == before, 10)

    def cleanup(self):
        for post_id in reversed(self.cleanup_posts):
            try:
                http(self.a.base, self.token, "DELETE", "/posts/" + post_id)
            except Exception as e:  # noqa: BLE001
                print("  cleanup %s: %s" % (post_id, e))
        if self.app_id:
            try:
                http(self.a.base, self.token, "DELETE", "/v1/apps/" + self.app_id, prefix="/plugins/org.relaychat.browser")
                print("  deleted app %s" % self.app_id)
            except Exception as e:  # noqa: BLE001
                print("  cleanup app: %s" % e)

    def run(self):
        state = self.remote("state").get("state", {})
        primary = state.get("primaryAccountId")
        mine = next((a for a in state.get("uiAccounts", []) if a.get("username") == self.a.person), None)
        if mine and mine.get("accountId") != primary:
            self.remote("switch", "username=" + self.a.person)
            time.sleep(6)
        topics_override = None
        try:
            if "topics" in self.a.cases or "slash" in self.a.cases:
                topics_override = self.remote("bot-topics-state").get("extra", {})
                self.remote("bot-topics", "mode=on", "bot=" + self.bot["username"])
                time.sleep(3)
            for case in self.a.cases.split(","):
                getattr(self, "case_" + case.replace("-", "_"))()
        finally:
            self.cleanup()
            if topics_override is not None:
                # Back to automatic for this bot (the smoke only forced it on).
                self.remote("bot-topics", "mode=auto", "bot=" + self.bot["username"])
            with open(os.path.join(self.a.shots, "checks.json"), "w") as f:
                json.dump(self.checks, f, indent=2, ensure_ascii=False)
        failed = [c for c in self.checks if not c["ok"]]
        print("%d checks, %d failed" % (len(self.checks), len(failed)))
        return 1 if failed else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--person", default="carol")
    ap.add_argument("--shots", required=True)
    ap.add_argument("--cases", default="app-update,topics,slash")
    ap.add_argument("--base", default="http://127.0.0.1:8065")
    a = ap.parse_args()
    sys.exit(Smoke(a).run())


if __name__ == "__main__":
    main()
