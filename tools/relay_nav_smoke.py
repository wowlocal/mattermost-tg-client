#!/usr/bin/env python3
"""Navigation smoke, iOS (docs/relay-nav-activity-hub.md §1-§4, §6): the tab bar (Chats · Activity · Settings and the
round Apps button), the Activity tab's per-segment badges after a seeded thread reply and channel mention, the Apps
button's tap and long press (the launcher), the composer's Apps icon in an ordinary chat, a bot DM's Apps pill and the
card it opens.

Drives a debug build on a simulator through the debug remote (tools/relay-remote.py `nav do=…`, `chat`, `back`) and,
with --axe, real touches at the frames the remote reports (tools/relay-axe.py). Seeds through the Mattermost REST API:
a second person (--sender) posts a root that @-mentions the person under test in a channel both are in (a channel
mention, and the person follows the thread), then replies in its thread (an unread followed thread). Tokens are read
from files and never printed.

    tools/relay_nav_smoke.py --udid <sim> --shots <dir> --sender-token-file <file> --person carol \\
        [--channel <team>/<channel-name>] [--bot <bot username with apps for the person>] [--axe <AXe binary>] \\
        [--base http://127.0.0.1:8065] [--cases tabs,badges,apps-button,launcher,composer,pill]

  tabs         the tab bar: Chats, Activity, Settings in the row and Apps as the round button (phone); on a vertical
               (iPad side) bar Apps is an ordinary item
  badges       seed a mention + a thread reply: the Mentions and Threads segment badges and the tab's "@N" go up
  apps-button  a tap on the round button (AXe at its frame, else `nav do=apps-button`) selects the Apps tab
  launcher     the long press (AXe --hold at the button, else `nav do=launcher`): the menu lists apps / All Apps
  composer     an ordinary chat (--channel): the composer's Apps icon is there; its tap opens the launcher
  pill         the bot's DM (--bot): the Apps pill; its tap opens the bot's menu or, for one app, the app (card or
               full screen per its open mode); the card collapses

Screenshots go to --shots with index.json; checks to checks.json there. Exit status 1 when a check fails.
"""
import argparse
import json
import os
import subprocess
import sys
import time
import urllib.parse
import urllib.request

TOOLS = os.path.dirname(os.path.abspath(__file__))


def http(base, token, method, path, body=None, timeout=20):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(base + "/api/v4" + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read()
        return json.loads(raw) if raw else {}


class Smoke:
    def __init__(self, a):
        self.a = a
        self.checks = []
        self.shots = []
        os.makedirs(a.shots, exist_ok=True)
        self.env = dict(os.environ)
        if a.axe:
            self.env["AXE"] = a.axe

    # The app.

    def remote(self, *args, timeout=25):
        env = dict(self.env, RELAY_REMOTE_TIMEOUT=str(timeout))
        out = subprocess.run([sys.executable, os.path.join(TOOLS, "relay-remote.py"), self.a.udid, *args],
                             capture_output=True, text=True, env=env)
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"ok": False, "error": (out.stdout[-300:] + out.stderr[-300:]).strip(), "extra": {}}
        result.setdefault("extra", {})
        return result

    def nav(self, what, **kw):
        """`nav do=<what>` with arguments (`op=` is the card's own argument, so not this parameter's name)."""
        return self.remote("nav", "do=" + what, *["%s=%s" % (k, v) for k, v in kw.items()])

    def state(self):
        return self.nav("state").get("extra", {})

    def axe(self, *args):
        return subprocess.run([sys.executable, os.path.join(TOOLS, "relay-axe.py"), self.a.udid, *[str(x) for x in args]],
                              capture_output=True, text=True, env=self.env)

    def tap_frame(self, frame, hold=None):
        """A real touch at the centre of a window frame [x, y, w, h] (needs --axe)."""
        x, y = frame[0] + frame[2] / 2.0, frame[1] + frame[3] / 2.0
        args = ["tap-xy", "%.1f" % x, "%.1f" % y]
        if hold:
            args += ["--hold", str(hold)]
        return self.axe(*args).returncode == 0

    def shot(self, name, what):
        path = os.path.join(self.a.shots, "%02d-%s.png" % (len(self.shots) + 1, name))
        subprocess.run(["xcrun", "simctl", "io", self.a.udid, "screenshot", path], capture_output=True)
        self.shots.append({"file": os.path.basename(path), "what": what})
        print("  shot:", os.path.basename(path), "-", what)

    def check(self, name, ok, detail=""):
        self.checks.append({"check": name, "ok": bool(ok), "detail": detail})
        print("  %s %s %s" % ("PASS" if ok else "FAIL", name, detail))
        return ok

    def back_to_root(self):
        for _ in range(6):
            top = self.state().get("top", "")
            if top in ("", "TabBarControllerImpl") or "TabBar" in top:
                break
            self.remote("back")
            time.sleep(0.6)

    def tab(self, state, name):
        return next((t for t in state.get("tabs", []) if t.get("name") == name), None)

    def segment(self, state, sid):
        return next((s for s in state.get("activity", {}).get("segments", []) if s.get("id") == sid), {})

    def wait_state(self, predicate, timeout=20.0):
        deadline = time.time() + timeout
        state = self.state()
        while time.time() < deadline:
            if predicate(state):
                return state, True
            time.sleep(1.0)
            state = self.state()
        return state, predicate(state)

    # Cases.

    def case_tabs(self):
        print("tabs")
        self.back_to_root()
        self.nav("tab", name="chats")
        state = self.state()
        names = [t.get("name") for t in state.get("tabs", [])]
        self.check("tabs.list", names[:1] == ["chats"] and "activity" in names and "apps" in names and "settings" in names
                   and "threads" not in names and "mentions" not in names, "tabs %s" % names)
        apps = self.tab(state, "apps") or {}
        if state.get("tabBar") == "vertical":
            self.check("tabs.apps-side-item", not apps.get("roundButton"), "vertical bar: Apps is an ordinary item")
        else:
            frame = apps.get("frame") or [0, 0, 0, 0]
            others = [t for t in state.get("tabs", []) if t.get("name") != "apps" and t.get("frame")]
            right_of_row = all(frame[0] >= t["frame"][0] + t["frame"][2] for t in others)
            # As tall as the bar beside it: 64 pt next to a regular bar, 48 pt next to a compact one (iPad's split
            # column, landscape phones).
            self.check("tabs.apps-round-button", apps.get("roundButton") and abs(frame[2] - frame[3]) < 1.0
                       and (abs(frame[2] - 64) < 1.0 or abs(frame[2] - 48) < 1.0) and right_of_row, "frame %s" % frame)
        self.shot("tabs", "the tab bar: Chats · Activity · Settings and the round Apps button")

    def seed(self):
        a = self.a
        token = open(os.path.expanduser(a.sender_token_file)).read().strip()
        sender = http(a.base, token, "GET", "/users/me")
        person = http(a.base, token, "GET", "/users/username/" + a.person)
        if a.channel:
            team, _, name = a.channel.partition("/")
            channel = http(a.base, token, "GET", "/teams/name/%s/channels/name/%s" % (urllib.parse.quote(team), urllib.parse.quote(name)))
        else:
            team = http(a.base, token, "GET", "/users/me/teams")[0]
            channel = http(a.base, token, "GET", "/teams/%s/channels/name/town-square" % team["id"])
        stamp = time.strftime("%H:%M:%S")
        root = http(a.base, token, "POST", "/posts", {"channel_id": channel["id"],
                                                      "message": "@%s nav smoke %s: a mention (and a thread)" % (person["username"], stamp)})
        time.sleep(1.5)
        http(a.base, token, "POST", "/posts", {"channel_id": channel["id"], "root_id": root["id"],
                                               "message": "nav smoke %s: a reply in the thread" % stamp})
        print("  seeded in %s as %s: root %s + a reply" % (channel.get("name"), sender["username"], root["id"]))
        return channel

    def case_badges(self):
        print("badges")
        self.back_to_root()
        self.nav("tab", name="chats")
        before = self.state()
        b_mentions = self.segment(before, "mentions").get("badge", 0)
        b_threads = self.segment(before, "threads").get("badge", 0)
        self.seed()
        state, ok = self.wait_state(lambda s: self.segment(s, "mentions").get("badge", 0) > b_mentions
                                    and self.segment(s, "threads").get("badge", 0) > b_threads, timeout=30)
        m, t = self.segment(state, "mentions"), self.segment(state, "threads")
        self.check("badges.mentions-segment", m.get("badge", 0) > b_mentions and m.get("accent"), "%s -> %s" % (b_mentions, m.get("badge")))
        self.check("badges.threads-segment", t.get("badge", 0) > b_threads, "%s -> %s" % (b_threads, t.get("badge")))
        activity = self.tab(state, "activity") or {}
        self.check("badges.tab", activity.get("badge", "").startswith("@"), "tab badge %r" % activity.get("badge"))
        self.check("badges.mentions-total", state.get("mentionsTotal", 0) >= m.get("badge", 0), "total %s" % state.get("mentionsTotal"))
        self.shot("badges-tab", "the Activity tab's badge after the seeded mention and reply")
        self.nav("segment", id="mentions")
        state, _ = self.wait_state(lambda s: s.get("activity", {}).get("mentionsUnreadRows", 0) > 0, timeout=15)
        self.check("badges.mentions-unread-rows", state.get("activity", {}).get("mentionsUnreadRows", 0) > 0,
                   "unread rows %s of %s" % (state.get("activity", {}).get("mentionsUnreadRows"), state.get("activity", {}).get("mentionsRows")))
        self.shot("mentions", "Mentions: the unread mention first, with its badge")
        self.nav("segment", id="threads")
        state = self.state()
        self.check("badges.threads-team-button", bool(state.get("activity", {}).get("team")), "team %r" % state.get("activity", {}).get("team"))
        self.shot("threads", "Threads: the unread thread; the team menu button")

    def case_apps_button(self):
        print("apps-button")
        self.back_to_root()
        self.nav("tab", name="chats")
        state = self.state()
        apps = self.tab(state, "apps") or {}
        if self.a.axe and apps.get("frame"):
            self.tap_frame(apps["frame"])
            time.sleep(1.0)
        else:
            self.nav("apps-button")
        state = self.state()
        self.check("apps-button.selects-apps", state.get("selectedTab") == "apps", "selected %r" % state.get("selectedTab"))
        self.shot("apps-tab", "the Apps tab after the button's tap; the button shows the selection")
        self.nav("tab", name="chats")

    def case_launcher(self):
        print("launcher")
        self.back_to_root()
        self.nav("tab", name="chats")
        state = self.state()
        apps = self.tab(state, "apps") or {}
        if self.a.axe and apps.get("frame"):
            self.tap_frame(apps["frame"], hold=0.9)
            time.sleep(1.2)
        else:
            self.nav("launcher")
        state = self.state()
        launcher = state.get("launcher", {})
        items = launcher.get("lastItems", [])
        self.check("launcher.shown", launcher.get("menuUp") and "all-apps" in items, "items %s" % items)
        expected = len(launcher.get("apps", []))
        self.check("launcher.apps", sum(1 for i in items if i.startswith("app:")) == expected, "apps %s" % launcher.get("apps"))
        self.check("launcher.hub-row", ("hub" in items) == bool(state.get("hub", {}).get("available")), "hub %s" % state.get("hub"))
        self.shot("launcher", "the launcher: widget peeks, recent apps, Hub, All Apps")
        self.nav("launcher-dismiss")

    def case_composer(self):
        print("composer")
        if not self.a.channel:
            self.check("composer.skipped", True, "no --channel")
            return
        self.back_to_root()
        self.remote("chat", "query=" + self.a.channel)
        time.sleep(1.5)
        state = self.state()
        composer = state.get("composer", {})
        has_apps = bool(state.get("apps"))
        if not has_apps:
            self.check("composer.no-apps-no-icon", composer.get("mode") == "none", "mode %r" % composer.get("mode"))
            return
        self.check("composer.icon", composer.get("mode") == "icon" and composer.get("visible"), "mode %r frame %s" % (composer.get("mode"), composer.get("frame")))
        self.shot("composer-icon", "an ordinary chat: the Apps icon at the composer's left")
        if self.a.axe and composer.get("frame"):
            self.tap_frame(composer["frame"])
            time.sleep(1.2)
        else:
            self.nav("composer-apps")
        state = self.state()
        self.check("composer.launcher", state.get("launcher", {}).get("menuUp"), "items %s" % state.get("launcher", {}).get("lastItems"))
        self.shot("composer-launcher", "the composer icon's tap: the launcher")
        self.nav("launcher-dismiss")
        self.remote("back")

    def case_pill(self):
        print("pill")
        if not self.a.bot:
            self.check("pill.skipped", True, "no --bot")
            return
        self.back_to_root()
        self.remote("chat", "query=dm:" + self.a.bot)
        time.sleep(1.5)
        state = self.state()
        composer = state.get("composer", {})
        self.check("pill.shown", composer.get("mode", "").startswith("pill") and composer.get("bot"), "mode %r bot %r" % (composer.get("mode"), composer.get("bot")))
        self.shot("pill", "the bot's DM: the Apps pill left of the composer")
        if self.a.axe and composer.get("frame"):
            self.tap_frame(composer["frame"])
        else:
            self.nav("composer-apps")
        time.sleep(1.8)
        state = self.state()
        card = state.get("card", {})
        bot_apps = [app for app in state.get("apps", []) if app.get("bot") == composer.get("bot")]
        if card.get("up"):
            self.check("pill.card", True, "card %s" % card)
            self.shot("pill-card", "the app's card over the chat, out of the pill")
            self.nav("card", op="collapse")
            time.sleep(1.0)
            self.check("pill.card-collapsed", not self.state().get("card", {}).get("up"))
        elif state.get("launcher", {}).get("menuUp"):
            self.check("pill.menu", True, "items %s" % state.get("launcher", {}).get("lastItems"))
            self.shot("pill-menu", "the pill's menu: the bot's widgets and apps")
            self.nav("launcher-dismiss")
            expand = next((app for app in bot_apps if app.get("openMode") == "expand"), None)
            if expand:
                self.nav("open-app", app=expand["id"])
                time.sleep(1.8)
                card = self.state().get("card", {})
                self.check("pill.card", card.get("up"), "card %s" % card)
                self.shot("pill-card", "the app's card over the chat")
                self.nav("card", op="collapse")
        else:
            top = state.get("top", "")
            self.check("pill.opened-full-screen", "RelayAppScreen" in top, "top %r, %d bot apps" % (top, len(bot_apps)))
            self.shot("pill-app", "the bot's only app, full screen")
        self.back_to_root()

    def run(self):
        cases = [c.strip() for c in self.a.cases.split(",") if c.strip()]
        for case in cases:
            getattr(self, "case_" + case.replace("-", "_"))()
        with open(os.path.join(self.a.shots, "index.json"), "w") as f:
            json.dump(self.shots, f, indent=2)
        with open(os.path.join(self.a.shots, "checks.json"), "w") as f:
            json.dump(self.checks, f, indent=2)
        failed = [c for c in self.checks if not c["ok"]]
        print("%d checks, %d failed" % (len(self.checks), len(failed)))
        return 1 if failed else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--shots", required=True, help="directory for screenshots, index.json and checks.json")
    ap.add_argument("--axe", help="AXe binary: real touches at the reported frames (default: debug remote ops)")
    ap.add_argument("--sender-token-file", help="another person's token (posts the mention and the reply; never printed)")
    ap.add_argument("--person", default="carol", help="the username signed in to the app under test")
    ap.add_argument("--channel", help="<team name>/<channel name> both are in (default: the sender's first team's town-square; "
                                      "also the ordinary chat of the composer case)")
    ap.add_argument("--bot", help="username of a bot with apps for the person (the pill case)")
    ap.add_argument("--base", default="http://127.0.0.1:8065")
    ap.add_argument("--cases", default="tabs,badges,apps-button,launcher,composer,pill")
    a = ap.parse_args()
    if "badges" in a.cases and not a.sender_token_file:
        ap.error("the badges case needs --sender-token-file")
    sys.exit(Smoke(a).run())


if __name__ == "__main__":
    main()
