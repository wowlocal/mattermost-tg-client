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
        [--base http://127.0.0.1:8065] [--cases tabs,badges,apps-button,launcher,composer,pill,drawer,drawer-widget]
        [--seed-token-file <bot token> --seed-apps 10]   # push test apps for --person first (the drawer needs > 8)

  tabs         the tab bar: Chats, Activity, Settings in the row and Apps as the round button (phone); on a vertical
               (iPad side) bar Apps is an ordinary item
  badges       seed a mention + a thread reply: the Mentions and Threads segment badges and the tab's "@N" go up
  apps-button  a tap on the round button (AXe at its frame, else `nav do=apps-button`) selects the Apps tab
  launcher     the long press (AXe --hold at the button, else `nav do=launcher`): the menu lists apps / All Apps
  composer     an ordinary chat (--channel): the composer's Apps icon is there; its tap opens the launcher
  pill         the bot's DM (--bot): the Apps pill; its tap opens the bot's menu or, for one app, the app (card or
               full screen per its open mode); the card collapses
  drawer-search  the search field at full only above 16 visible apps (apps-drawer.json search_min_apps): none with
               the person's own apps; with --seed-token-file seeds "search-seed-*" apps up to 16 (none) and 17
               (search, apps only), then deletes them
  drawer-a11y  VoiceOver basics (the drawer is the modal; its header adjustable half/full; Close), Reduce Motion and a
               compact height (full only) through the debug overrides
  drawer-widget  an interactive widget's button (--drawer-widget, default the drawer-cart fixture) touched for real on the
               Apps tab and in the drawer at half: each starts a task (cancelled at once); the drawer still grows from a
               drag on the live widget and closes with a swipe down (needs --axe and the person's token); with the bot's
               token, a fresh copy's confirm: 'none' question shows over the drawer and its answer reaches the page
  drawer       the Apps drawer (docs/relay-apps-drawer.md), phone: the button's tap opens it at half (the tab stays);
               a pull (AXe drag on the header) grows it to full (search above 16 apps); an app opens by its open
               mode (card over the drawer, or full screen); a widget's card collapses back to the drawer; a swipe down
               closes it; the long press is still the launcher. iPad (side bar or a wide window): the tap opens the tab.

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


def plugin_http(base, token, method, path, body=None, timeout=20):
    """The apps plugin's REST API (/plugins/org.relaychat.browser/v1/...)."""
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(base + "/plugins/org.relaychat.browser" + path, data=data, method=method,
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

    def is_phone(self, state):
        """A phone with a horizontal bar: the round button's tap opens the Apps drawer there. An iPad opens the tab
        (its portrait bar is horizontal too, with the button left of 700 pt: the device's form decides)."""
        apps = self.tab(state, "apps") or {}
        frame = apps.get("frame") or [0, 0, 0, 0]
        form = self.remote("apps", "do=state").get("extra", {}).get("device", {}).get("form")
        if form == "tablet":
            return False
        return state.get("tabBar") == "horizontal" and frame[0] + frame[2] < 700

    def case_apps_button(self):
        print("apps-button")
        self.back_to_root()
        self.nav("tab", name="chats")
        state = self.state()
        apps = self.tab(state, "apps") or {}
        phone = self.is_phone(state)
        if self.a.axe and apps.get("frame"):
            self.tap_frame(apps["frame"])
            time.sleep(1.0)
        elif phone:
            self.nav("drawer-open")
        else:
            self.nav("apps-button")
        # The drawer settles at half (a loaded machine can take over a second).
        state, _ = self.wait_state(lambda s: not phone or s.get("drawer", {}).get("phase") == "open", timeout=4)
        if phone:
            # A phone: the drawer, and the tab stays where it was.
            self.check("apps-button.opens-drawer", state.get("drawer", {}).get("phase") == "open" and state.get("selectedTab") == "chats",
                       "drawer %s, selected %r" % (state.get("drawer", {}).get("phase"), state.get("selectedTab")))
            self.shot("apps-drawer", "the button's tap on a phone: the Apps drawer at half")
            self.nav("drawer-close")
        else:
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

    def seed_apps(self, count=None, prefix="drawer", start=0, icons_only=False):
        """Pushes `count` (--seed-apps) test apps for --person as the bot of --seed-token-file (copies of
        RelayLab/MockApps under new slugs "<prefix>-<source>-<n>" and names), so the drawer has more than 8 apps and
        some widgets."""
        import shutil
        import tempfile
        a = self.a
        count = a.seed_apps if count is None else count
        token = self.seed_token()
        person = http(a.base, token, "GET", "/users/username/" + a.person)
        mocks = os.path.join(os.path.dirname(TOOLS), "RelayLab", "MockApps")
        # pulse and shortcut-free have no icon (widgets only).
        kinds = ("tap-counter", "mac-status", "reading-list") if icons_only else ("tap-counter", "mac-status", "reading-list", "pulse", "shortcut-free")
        sources = [m for m in kinds if os.path.isdir(os.path.join(mocks, m))]
        icons = ["🚀", "☕", "💶", "🌿", "🫘", "💧", "🔀", "⛅", "🧳", "📦", "💊", "🍳", "✅", "📖", "🗒️", "🏋️"]
        work = tempfile.mkdtemp(prefix="relay-drawer-apps-")
        folders = []
        for index in range(start, start + count):
            source = sources[index % len(sources)]
            folder = os.path.join(work, "%s-%s-%d" % (prefix, source, index + 1))
            shutil.copytree(os.path.join(mocks, source), folder)
            meta_path = os.path.join(folder, "lab.json")
            meta = json.load(open(meta_path)) if os.path.exists(meta_path) else {}
            meta["name"] = "%s %d" % (meta.get("name", source.title()), index + 1)
            meta["icon"] = icons[index % len(icons)]
            json.dump(meta, open(meta_path, "w"))
            folders.append(folder)
        if not folders:
            return
        env = dict(os.environ, RELAY_BROWSER_MM_URL=a.base, RELAY_BROWSER_MM_TOKEN=token)
        out = subprocess.run([sys.executable, os.path.join(TOOLS, "relay-lab-push.py"), "--user", person["id"], *folders], capture_output=True, text=True, env=env)
        print("  seeded %d apps for %s: %s" % (len(folders), a.person, (out.stdout.strip().splitlines() or [out.stderr.strip()[-200:]])[-1]))
        shutil.rmtree(work, ignore_errors=True)

    def unseed_apps(self, prefix):
        """Deletes the bot's apps for --person whose slug starts with "<prefix>-" (DELETE /v1/apps/{id})."""
        a = self.a
        token = self.seed_token()
        person = http(a.base, token, "GET", "/users/username/" + a.person)
        listing = plugin_http(a.base, token, "GET", "/v1/apps?user_id=" + person["id"])
        gone = 0
        for app in listing.get("apps", []):
            if (app.get("slug") or "").startswith(prefix + "-") and not app.get("deleted"):
                plugin_http(a.base, token, "DELETE", "/v1/apps/" + app["id"])
                gone += 1
        print("  deleted %d seeded apps (%s-*)" % (gone, prefix))
        return gone

    def drawer(self):
        return self.state().get("drawer", {})

    def tab_widget_frames(self):
        """The Apps tab's widget glass frames by drawer key (`widget:<app>/<widget>`): (size, [x, y, w, h])."""
        self.nav("tab", name="apps")
        time.sleep(1.0)
        tiles = self.remote("apps", "do=widgets").get("extra", {}).get("tiles", [])
        self.nav("tab", name="chats")
        time.sleep(0.5)
        out = {}
        for t in tiles:
            item = t.get("item", "")
            if item.startswith("widget:") and item.count(":") == 2:
                key, size = item.rsplit(":", 1)
                out[key] = (size, t.get("frame"))
        return out

    def check_drawer_sizes(self, d, tab, label):
        """Every drawer widget has the tab's size class, width and height (within 2 pt; the drawer packs its widgets
        on their own, so x and y may differ), and its picture is never cropped or offset (pictureFit exact, width or
        height; TestFlight 32296)."""
        bad = []
        seen = 0
        for t in d.get("tiles", []):
            if not t.get("key", "").startswith("widget:"):
                continue
            seen += 1
            size, frame = tab.get(t["key"], (None, None))
            mine = t.get("frame") or [0, 0, 0, 0]
            if size is None or frame is None:
                bad.append("%s not on the tab" % t["key"])
                continue
            if t.get("size") != size or any(abs(mine[i] - frame[i]) > 2.0 for i in (2, 3)):
                bad.append("%s %s %s vs tab %s %s" % (t["key"], t.get("size"), [round(v) for v in mine], size, frame))
            if t.get("picture") and t.get("pictureFit") not in ("exact", "width", "height"):
                bad.append("%s pictureFit %r" % (t["key"], t.get("pictureFit")))
        self.check("drawer.sizes-match-tab-" + label, seen > 0 and not bad, "%d widgets; %s" % (seen, "; ".join(bad[:4]) or "all match"))

    def drawer_full(self):
        """Opens the drawer and pulls it to full (the detent op); the drawer's state at full."""
        self.nav("drawer-close")
        self.nav("drawer-open")
        time.sleep(0.8)
        self.nav("drawer-detent", value="full")
        time.sleep(0.5)
        return self.drawer()

    def case_drawer_search(self):
        """The search field shows at full only with more than 16 visible apps (search_min_apps in
        apps-drawer.json): none with the person's own apps (16 or fewer), then seeds apps up to 16 (still none) and
        one more (17: search, apps only), then deletes the seed."""
        print("drawer-search")
        prefix = "search-seed"
        if not self.is_phone(self.state()):
            print("  (not a phone: no drawer)")
            return
        self.back_to_root()
        self.nav("tab", name="chats")
        d = self.drawer_full()
        own = d.get("appCount", 0)
        self.check("drawer-search.none-at-%d" % own, own > 16 or (not d.get("searchShown") and not d.get("searchable")),
                   "%d apps: search %s searchable %s" % (own, d.get("searchShown"), d.get("searchable")))
        self.shot("drawer-full-no-search", "%d apps: full without search, Suggested first" % own)
        self.nav("drawer-close")
        if not self.a.seed_token_file:
            print("  (no --seed-token-file: the 16/17 boundary is not seeded)")
            return
        try:
            seeded = 0
            if own < 16:
                # Numbered from 11: the drawer case's seed is 1-10 ("Mac Status 2" twice read as one app listed twice).
                self.seed_apps(16 - own, prefix=prefix, start=10, icons_only=True)
                seeded = 16 - own
                time.sleep(4.0)
                d = self.drawer_full()
                self.check("drawer-search.none-at-16", d.get("appCount") == 16 and not d.get("searchShown"),
                           "%s apps: search %s" % (d.get("appCount"), d.get("searchShown")))
                self.nav("drawer-close")
            have = max(own, 16)
            self.seed_apps(max(1, 17 - have), prefix=prefix, start=10 + seeded, icons_only=True)
            time.sleep(4.0)
            d = self.drawer_full()
            self.check("drawer-search.shown-at-17", d.get("appCount", 0) >= 17 and d.get("searchShown") and d.get("searchable"),
                       "%s apps: search %s" % (d.get("appCount"), d.get("searchShown")))
            self.shot("drawer-full-search", "%s apps: full with search" % d.get("appCount"))
            names = [t["name"] for t in d.get("tiles", []) if t["key"].startswith("app:")]
            needle = (names[-1] if names else "a")[:4]
            if d.get("searchShown"):
                self.nav("drawer-search", q=needle)
            d = self.drawer()
            self.check("drawer-search.apps-only", d.get("query") == needle and 0 < len(d.get("allApps", [])) and not d.get("moreWidgets")
                       and not d.get("suggested"), "q %r -> %d apps, %d widgets" % (needle, len(d.get("allApps", [])), len(d.get("moreWidgets", []))))
            self.shot("drawer-search-query", "search %r: apps only" % needle)
            self.nav("drawer-search", q="")
            self.nav("drawer-close")
        finally:
            gone = self.unseed_apps(prefix)
        time.sleep(4.0)
        d = self.drawer_full()
        self.check("drawer-search.seed-deleted", gone > 0 and d.get("appCount") == own and not d.get("searchShown"),
                   "%d deleted, %s apps, search %s" % (gone, d.get("appCount"), d.get("searchShown")))
        self.nav("drawer-close")

    def case_drawer(self):
        print("drawer")
        if self.a.seed_apps and self.a.seed_token_file:
            self.seed_apps()
            time.sleep(4.0)
        self.back_to_root()
        self.nav("tab", name="chats")
        state = self.state()
        apps = self.tab(state, "apps") or {}
        if not self.is_phone(state):
            # iPad side bar or a wide window: the button (or item) still opens the Apps tab.
            if self.a.axe and apps.get("frame"):
                self.tap_frame(apps["frame"])
                time.sleep(1.0)
            else:
                self.nav("apps-button")
            state = self.state()
            self.check("drawer.ipad-tap-opens-tab", state.get("selectedTab") == "apps" and state.get("drawer", {}).get("phase") == "closed",
                       "selected %r, drawer %s" % (state.get("selectedTab"), state.get("drawer", {}).get("phase")))
            self.shot("drawer-ipad-tab", "iPad: the Apps item opens the full tab, no drawer")
            self.nav("tab", name="chats")
            return
        tab_frames = self.tab_widget_frames()
        # The tap: half, the tab stays.
        if self.a.axe and apps.get("frame"):
            self.tap_frame(apps["frame"])
            time.sleep(1.2)
        else:
            self.nav("drawer-open")
        state, _ = self.wait_state(lambda s: s.get("drawer", {}).get("phase") == "open", timeout=5)
        d = state.get("drawer", {})
        many = d.get("appCount", 0) > 8 or bool(d.get("moreWidgets"))
        self.check("drawer.tap-opens-half", d.get("phase") == "open" and d.get("detent") == "half" and state.get("selectedTab") == "chats",
                   "phase %s detent %s selected %r" % (d.get("phase"), d.get("detent"), state.get("selectedTab")))
        self.check("drawer.half-content", len(d.get("suggested", [])) <= 8 and (not d.get("widgetCount") or len(d.get("topWidgets", [])) >= min(2, d.get("widgetCount", 0)))
                   and (bool(d.get("hint")) == many), "suggested %d, top widgets %d, hint %r" % (len(d.get("suggested", [])), len(d.get("topWidgets", [])), d.get("hint")))
        self.shot("drawer-half", "the drawer at half: Suggested and the top widgets")
        if d.get("widgetCount", 0) > 0:
            self.check_drawer_sizes(d, tab_frames, "half")
        # The pull: a real drag on the header (or the detent op).
        if many:
            header = d.get("headerFrame")
            if self.a.axe and header:
                x, y = header[0] + header[2] / 2.0, header[1] + 20.0
                self.axe("swipe", "%.0f" % x, "%.0f" % y, "%.0f" % x, "%.0f" % max(80.0, y - 500.0), "--duration", "0.35")
                time.sleep(1.0)
            else:
                self.nav("drawer-detent", value="full")
            d = self.drawer()
            self.check("drawer.pull-to-full", d.get("detent") == "full" and bool(d.get("searchShown")) == bool(d.get("searchable")),
                       "detent %s, search %s (searchable %s)" % (d.get("detent"), d.get("searchShown"), d.get("searchable")))
            self.shot("drawer-full", "the drawer at full: all apps, more widgets (search above 16 apps)")
            if d.get("widgetCount", 0) > 0:
                self.check_drawer_sizes(d, tab_frames, "full")
        # Search (drawer-search has the 16/17 boundary).
        if many and d.get("searchable"):
            names = [t["name"] for t in d.get("tiles", []) if t["key"].startswith("app:")]
            needle = (names[-1] if names else "a")[:4]
            self.nav("drawer-search", q=needle)
            d = self.drawer()
            matches = d.get("allApps", [])
            self.check("drawer.search-filters", d.get("query") == needle and 0 < len(matches) <= d.get("appCount", 0)
                       and not d.get("moreWidgets") and not d.get("suggested"), "q %r -> %d apps" % (needle, len(matches)))
            self.shot("drawer-search", "search %r" % needle)
            self.nav("drawer-search", q="")
            self.nav("drawer-detent", value="half")
        # An app by its open mode.
        d = self.drawer()
        modes = {app["id"]: app.get("openMode") for app in state.get("apps", [])}
        app_key = next((k for k in d.get("suggested", []) if k.startswith("app:")), None)
        if app_key:
            mode = modes.get(app_key[4:], "")
            self.nav("drawer-tap", id=app_key)
            time.sleep(1.5)
            state = self.state()
            if mode == "expand":
                card = state.get("drawer", {}).get("card", {})
                self.check("drawer.app-card", card.get("up") and state.get("drawer", {}).get("phase") == "open", "card %s" % card)
                self.shot("drawer-app-card", "%s: its card over the drawer" % app_key)
                self.nav("card", op="collapse")
                time.sleep(1.0)
                self.check("drawer.card-back-to-drawer", self.drawer().get("phase") == "open", "phase %s" % self.drawer().get("phase"))
            else:
                self.check("drawer.app-full-screen", "RelayAppScreen" in state.get("top", "") and state.get("drawer", {}).get("phase") == "closed",
                           "top %r drawer %s" % (state.get("top"), state.get("drawer", {}).get("phase")))
                self.shot("drawer-app-full", "%s: full screen, the drawer gone" % app_key)
                self.remote("back")
                time.sleep(1.0)
                self.nav("drawer-open")
        # A widget's card, and back to the drawer.
        d = self.drawer()
        widget_key = next(iter(d.get("topWidgets", [])), None)
        if widget_key:
            tile = next((t for t in d.get("tiles", []) if t["key"] == widget_key), {})
            self.check("drawer.widget-picture", tile.get("picture") is not None, "tile %s" % tile)
            self.nav("drawer-tap", id=widget_key)
            time.sleep(1.5)
            d = self.drawer()
            if d.get("lastAction", {}).get("action") == "card":
                self.check("drawer.widget-card", d.get("card", {}).get("up"), "card %s" % d.get("card"))
                self.shot("drawer-widget-card", "%s: its card over the drawer" % widget_key)
                self.nav("card", op="collapse")
                time.sleep(1.0)
                self.check("drawer.widget-card-back", self.drawer().get("phase") == "open")
        # Swipe down closes.
        d = self.drawer()
        header = d.get("headerFrame")
        if self.a.axe and header and d.get("phase") == "open":
            x, y = header[0] + header[2] / 2.0, header[1] + 20.0
            self.axe("swipe", "%.0f" % x, "%.0f" % y, "%.0f" % x, "%.0f" % (y + 600.0), "--duration", "0.25")
            time.sleep(1.0)
        else:
            self.nav("drawer-close")
        self.check("drawer.closes", self.drawer().get("phase") == "closed", "phase %s" % self.drawer().get("phase"))
        # The long press is still the launcher.
        state = self.state()
        apps = self.tab(state, "apps") or {}
        if self.a.axe and apps.get("frame"):
            self.tap_frame(apps["frame"], hold=0.9)
            time.sleep(1.2)
            state = self.state()
            self.check("drawer.long-press-launcher", state.get("launcher", {}).get("menuUp") and state.get("drawer", {}).get("phase") == "closed",
                       "launcher %s drawer %s" % (state.get("launcher", {}).get("menuUp"), state.get("drawer", {}).get("phase")))
            self.shot("drawer-long-press", "the long press: the launcher, not the drawer")
            self.nav("launcher-dismiss")

    def case_drawer_a11y(self):
        """VoiceOver basics (what the screen reader reaches: the drawer's modal; its header adjustable half/full with
        Close), Reduce Motion and a compact height (landscape: full only) through the debug overrides."""
        print("drawer-a11y")
        self.back_to_root()
        self.nav("tab", name="chats")
        self.nav("drawer-open")
        time.sleep(0.8)
        voiceover = self.nav("drawer-voiceover").get("extra", {}).get("voiceover", {})
        elements = voiceover.get("elements", [])
        self.check("drawer.voiceover-modal", voiceover.get("modal") == "RelayAppsDrawerView" and elements[:1] == ["Apps [half height]"],
                   "modal %r, first %r of %d" % (voiceover.get("modal"), elements[:1], voiceover.get("count", 0)))
        a11y = self.drawer().get("accessibility", {})
        self.check("drawer.voiceover-header", a11y.get("adjustable") and "Close" in a11y.get("actions", []), "%s" % a11y)
        self.nav("drawer-accessibility", op="increment")
        d = self.drawer()
        self.check("drawer.voiceover-increment", d.get("detent") == "full" and d.get("accessibility", {}).get("value") == "full height", "detent %s" % d.get("detent"))
        self.nav("drawer-accessibility", op="decrement")
        self.check("drawer.voiceover-decrement", self.drawer().get("detent") == "half")
        self.nav("drawer-accessibility", op="close")
        self.check("drawer.voiceover-close", self.drawer().get("phase") == "closed")
        # Reduce Motion: crossfades, same end states.
        self.nav("drawer-debug", reduceMotion="1")
        self.nav("drawer-open")
        time.sleep(0.6)
        ok = self.drawer().get("detent") == "half" and self.drawer().get("reduceMotion")
        self.nav("drawer-detent", value="full")
        ok = ok and self.drawer().get("detent") == "full"
        self.nav("drawer-close")
        ok = ok and self.drawer().get("phase") == "closed"
        self.check("drawer.reduce-motion", ok)
        # A compact height: full only.
        self.nav("drawer-debug", reduceMotion="default", compact="1")
        self.nav("drawer-open")
        time.sleep(0.6)
        d = self.drawer()
        self.check("drawer.compact-full-only", d.get("detent") == "full" and (d.get("detents") or {}).get("half") is None, "detent %s detents %s" % (d.get("detent"), d.get("detents")))
        self.shot("drawer-compact", "compact height (landscape override): the drawer opens at full")
        self.nav("drawer-debug", compact="default")
        self.nav("drawer-close")

    # The interactive widget in the drawer (owner, 2026-12-07: the phone-price dns-cart button did nothing there and
    # worked on the Apps tab).

    def seed_token(self):
        """The bot's token (--seed-token-file, else RELAY_NAV_SEED_TOKEN), or None."""
        if self.a.seed_token_file:
            return open(os.path.expanduser(self.a.seed_token_file)).read().strip()
        return os.environ.get("RELAY_NAV_SEED_TOKEN", "").strip() or None

    def person_token(self):
        if self.a.person_token_file:
            return open(os.path.expanduser(self.a.person_token_file)).read().strip()
        return os.environ.get("RELAY_NAV_PERSON_TOKEN", "").strip() or None

    def person_tasks(self, app):
        """The person's tasks for the app (GET /v2/app-tasks), or None without a token or on an error."""
        token = self.person_token()
        if not token:
            return None
        try:
            out = plugin_http(self.a.base, token, "GET", "/v2/app-tasks?app_id=" + urllib.parse.quote(app))
        except Exception as e:  # noqa: BLE001 (a smoke: say it and go on)
            print("  tasks: %s" % e)
            return None
        return out.get("tasks", []) if isinstance(out, dict) else (out or [])

    def cancel_tasks(self, app, ids=None):
        """Cancels the app's queued, running or waiting tasks (or just `ids`): the bot never works on the smoke's."""
        token = self.person_token()
        for t in self.person_tasks(app) or []:
            if (ids is None and t.get("state") in ("queued", "running", "needs_you")) or (ids is not None and t.get("id") in ids):
                try:
                    plugin_http(self.a.base, token, "POST", "/v2/app-tasks/%s/cancel" % t["id"], {})
                except Exception as e:  # noqa: BLE001
                    print("  cancel %s: %s" % (t.get("id"), e))

    def drawer_widget_js(self, key, code):
        """JS in the drawer's live page of a widget (`nav do=drawer-widget-js`): (ok, value or error)."""
        r = self.nav("drawer-widget-js", id=key, code=code)
        return r.get("ok"), (r.get("extra", {}).get("drawerWidgetJs") if r.get("ok") else r.get("error"))

    BUTTON_RECT = ("const r = document.getElementById('start').getBoundingClientRect(); "
                   "return {x: r.x, y: r.y, w: r.width, h: r.height, text: document.getElementById('start').textContent, "
                   "disabled: document.getElementById('start').disabled, status: document.getElementById('status').textContent}")

    def tap_widget_button(self, where, app, tile_frame, rect):
        """A real touch on the widget's button (`rect` in the tile) in `tile_frame` (window points); the new tasks the
        person's list got (each cancelled at once). The widget may also say the call ran without a task (the bot is
        offline: "Hermes не в сети"), which the caller reads from its status."""
        before = {t.get("id") for t in (self.person_tasks(app) or [])}
        x = tile_frame[0] + rect["x"] + rect["w"] / 2.0
        y = tile_frame[1] + rect["y"] + rect["h"] / 2.0
        self.axe("tap-xy", "%.1f" % x, "%.1f" % y)
        print("  %s: touch at %.0f,%.0f" % (where, x, y))
        new = []
        deadline = time.time() + 12.0
        while time.time() < deadline:
            time.sleep(1.0)
            new = [t for t in (self.person_tasks(app) or []) if t.get("id") not in before]
            if new:
                break
        if new:
            self.cancel_tasks(app, ids={t["id"] for t in new})
        return new

    def case_drawer_widget(self):
        """An interactive widget's control works in the drawer as on the Apps tab: --drawer-widget <app>/<widget>
        (default drawer-cart/dns-cart: tools/relay-drawer-widget-fixtures/drawer-cart, a copy of the owner's widget with a
        harmless task, pushed for --person), the person's token (--person-token-file or RELAY_NAV_PERSON_TOKEN) to list
        and cancel the tasks, --axe for real touches. The widget is moved to the tab's top (so the drawer shows it at
        half); its button is touched on the tab, then in the drawer, and each touch must start a task (cancelled at
        once). The drawer's own gestures still work over the live widget: a drag up that starts on it grows the sheet
        to full; a swipe down on the header closes it."""
        print("drawer-widget")
        if not self.a.axe:
            print("  (needs --axe: real touches)")
            return
        app, widget = self.a.drawer_widget.split("/", 1)
        key = "widget:%s/%s" % (app, widget)
        self.back_to_root()
        state = self.state()
        if not self.is_phone(state):
            print("  (not a phone: no drawer)")
            return
        self.cancel_tasks(app)
        # The Apps tab: the live page's button (its rect in the tile is the drawer's too: same size, same page).
        self.nav("tab", name="apps")
        time.sleep(1.5)
        moved = self.remote("apps", "do=move", "app=" + app, "widget=" + widget, "to=1")
        if not moved.get("ok"):
            print("  move: %s" % moved.get("error"))
        time.sleep(2.5)
        self.remote("apps", "do=reveal", "app=" + app, "widget=" + widget)
        time.sleep(1.0)
        tiles = self.remote("apps", "do=widgets").get("extra", {}).get("tiles", [])
        tile = next((t for t in tiles if t.get("item", "").startswith("widget:%s/%s:" % (app, widget))), None)
        r = self.remote("apps", "do=widget-js", "app=" + app, "widget=" + widget, "code=" + self.BUTTON_RECT)
        rect = r.get("extra", {}).get("value") if r.get("ok") else None
        if not self.check("drawer-widget.tab-live", tile is not None and isinstance(rect, dict) and rect.get("w"),
                          "tile %s rect %s %s" % (tile and tile.get("frame"), rect, r.get("error") or "")):
            return
        self.check("drawer-widget.tab-enabled", not rect.get("disabled"), "button %r disabled=%s status %r" % (rect.get("text"), rect.get("disabled"), rect.get("status")))
        self.shot("drawer-widget-tab", "the Apps tab: the interactive widget, before the touch")
        new = self.tap_widget_button("tab", app, tile["frame"], rect)
        after = self.remote("apps", "do=widget-js", "app=" + app, "widget=" + widget, "code=" + self.BUTTON_RECT).get("extra", {}).get("value") or {}
        self.shot("drawer-widget-tab-tapped", "the Apps tab: after the touch (%s)" % after.get("status"))
        self.check("drawer-widget.tab-starts-task", bool(new) or "Hermes" in (after.get("status") or ""),
                   "new tasks %s, status %r" % ([t.get("state") for t in new], after.get("status")))
        time.sleep(1.5)
        # The drawer at half: the same widget, live, its button touched for real.
        self.nav("tab", name="chats")
        time.sleep(1.0)
        self.nav("drawer-close")
        apps = self.tab(self.state(), "apps") or {}
        self.tap_frame(apps["frame"])
        state, _ = self.wait_state(lambda s: s.get("drawer", {}).get("phase") == "open", timeout=5)
        # The live page: ready a moment after the sheet settles (older builds have pictures only: no `live`).
        d, _ = self.wait_state(lambda s: any(t.get("key") == key and t.get("liveReady") for t in s.get("drawer", {}).get("tiles", [])), timeout=8)
        d = d.get("drawer", {})
        dtile = next((t for t in d.get("tiles", []) if t.get("key") == key), None)
        self.check("drawer-widget.drawer-shows", dtile is not None, "tiles %s" % [t.get("key") for t in d.get("tiles", [])])
        if dtile is None:
            self.nav("drawer-close")
            return
        self.check("drawer-widget.drawer-live", bool(dtile.get("liveReady")), "tile %s" % {k: dtile.get(k) for k in ("live", "liveReady", "picture", "frame")})
        ok, drect = self.drawer_widget_js(key, self.BUTTON_RECT)
        if ok and isinstance(drect, dict) and drect.get("w"):
            self.check("drawer-widget.drawer-enabled", not drect.get("disabled"), "button %r disabled=%s status %r" % (drect.get("text"), drect.get("disabled"), drect.get("status")))
        else:
            print("  drawer-widget-js: %s (the tab's rect is used)" % drect)
            drect = rect
        self.shot("drawer-widget-drawer", "the drawer at half: the interactive widget, before the touch")
        new = self.tap_widget_button("drawer", app, dtile.get("liveFrame") or dtile["frame"], drect)
        ok, after = self.drawer_widget_js(key, self.BUTTON_RECT)
        status = (after or {}).get("status") if ok and isinstance(after, dict) else None
        d = self.drawer()
        self.shot("drawer-widget-drawer-tapped", "the drawer: after the touch (%s)" % status)
        self.check("drawer-widget.drawer-starts-task", bool(new) or "Hermes" in (status or ""),
                   "new tasks %s, status %r, lastAction %s, phase %s" % ([t.get("state") for t in new], status, d.get("lastAction"), d.get("phase")))
        self.check("drawer-widget.drawer-stays", d.get("phase") == "open" and not d.get("card", {}).get("up"), "phase %s card %s" % (d.get("phase"), d.get("card")))
        # The sheet's own gestures over the live widget: a drag up from it grows the sheet, a swipe down closes.
        if d.get("detent") == "half" and (d.get("detents") or {}).get("full") is not None:
            f = dtile["frame"]
            x, y = f[0] + f[2] / 2.0, f[1] + f[3] / 2.0
            self.axe("swipe", "%.0f" % x, "%.0f" % y, "%.0f" % x, "%.0f" % max(80.0, y - 400.0), "--duration", "0.3")
            time.sleep(1.0)
            self.check("drawer-widget.drag-on-widget-grows", self.drawer().get("detent") == "full", "detent %s" % self.drawer().get("detent"))
        header = self.drawer().get("headerFrame")
        if header:
            x, y = header[0] + header[2] / 2.0, header[1] + 20.0
            self.axe("swipe", "%.0f" % x, "%.0f" % y, "%.0f" % x, "%.0f" % (y + 700.0), "--duration", "0.25")
            time.sleep(1.2)
            if self.drawer().get("phase") != "closed":
                header = self.drawer().get("headerFrame") or header
                x, y = header[0] + header[2] / 2.0, header[1] + 20.0
                self.axe("swipe", "%.0f" % x, "%.0f" % y, "%.0f" % x, "%.0f" % (y + 700.0), "--duration", "0.25")
                time.sleep(1.2)
        self.check("drawer-widget.swipe-closes", self.drawer().get("phase") == "closed", "phase %s" % self.drawer().get("phase"))
        self.cancel_tasks(app)
        self.drawer_widget_confirm(app)

    CONFIRM_NONE = ("window.__confirmOut = 'pending'; relay.agent.task({name: 'drawer-confirm', title: 'Drawer confirm check', "
                    "url: 'https://example.com/', instructions: 'Open the page and reply with its title. Do not click, type or buy anything.', "
                    "success: 'Return title (the page title).', data: {sku: 'drawer-tap'}, confirm: 'none', into: 'drawer_confirm_result', "
                    "status_key: 'drawer_confirm_status', result_keys: ['title']})"
                    ".then(v => window.__confirmOut = JSON.stringify(v), e => window.__confirmOut = 'error ' + (e && e.code)); return 'asked'")

    def drawer_widget_confirm(self, app):
        """The automatic-purchases question (a `confirm: 'none'` task of an app the person has not decided on) shows
        over the drawer and its answer reaches the page (2026-12-07: it was presented under the drawer, and the
        call waited for an answer nobody could give). Needs the bot's token (--seed-token-file or
        RELAY_NAV_SEED_TOKEN): a fresh copy of the fixture (no stored choice) is pushed, answered "Ask Before Paying"
        (nothing starts), and deleted."""
        import shutil
        import tempfile
        token = self.seed_token()
        if not token:
            print("  (no bot token: the confirm step is skipped)")
            return
        person = http(self.a.base, token, "GET", "/users/username/" + self.a.person)
        source = os.path.join(TOOLS, "relay-drawer-widget-fixtures", "drawer-cart")
        work = tempfile.mkdtemp(prefix="relay-drawer-confirm-")
        folder = os.path.join(work, "drawer-confirm-%d" % int(time.time()))
        shutil.copytree(source, folder)
        out = subprocess.run([sys.executable, os.path.join(TOOLS, "relay-lab-push.py"), "--user", person["id"], folder], capture_output=True,
                             text=True, env=dict(os.environ, RELAY_BROWSER_MM_URL=self.a.base, RELAY_BROWSER_MM_TOKEN=token))
        shutil.rmtree(work, ignore_errors=True)
        pushed = next((l.split(":")[0] for l in out.stdout.splitlines() if ": version" in l), None)
        if not self.check("drawer-widget.confirm-pushed", pushed, (out.stdout + out.stderr).strip()[-200:]):
            return
        key = "widget:%s/dns-cart" % pushed
        try:
            self.remote("apps", "do=pull")
            time.sleep(5.0)
            self.nav("tab", name="apps")
            time.sleep(1.5)
            self.remote("apps", "do=move", "app=" + pushed, "widget=dns-cart", "to=1")
            time.sleep(1.5)
            self.nav("tab", name="chats")
            self.nav("drawer-open")
            d, _ = self.wait_state(lambda s: any(t.get("key") == key and t.get("liveReady") for t in s.get("drawer", {}).get("tiles", [])), timeout=10)
            tile = next((t for t in d.get("drawer", {}).get("tiles", []) if t.get("key") == key and t.get("liveReady")), None)
            if not self.check("drawer-widget.confirm-live", tile is not None, "tiles %s" % [t.get("key") for t in d.get("drawer", {}).get("tiles", [])]):
                return
            # A touch on the page, off its controls (the user activation `relay.agent.task` needs), then the task.
            self.axe("tap-xy", "%.1f" % (tile["frame"][0] + 20.0), "%.1f" % (tile["frame"][1] + 12.0))
            time.sleep(0.8)
            self.drawer_widget_js(key, self.CONFIRM_NONE)
            time.sleep(2.5)
            shown = "Ask Before Paying" in self.axe("ocr").stdout
            self.shot("drawer-widget-confirm", "confirm: 'none' from the drawer: the question over the drawer")
            self.check("drawer-widget.confirm-over-drawer", shown and self.drawer().get("phase") == "open", "question on screen %s, drawer %s" % (shown, self.drawer().get("phase")))
            if shown:
                self.axe("tap-text", "Ask Before Paying", "--timeout", "3")
                time.sleep(2.5)
            ok, answer = self.drawer_widget_js(key, "return window.__confirmOut")
            self.check("drawer-widget.confirm-answer-reaches-page", ok and answer == "error confirm_declined" and self.drawer().get("phase") == "open",
                       "page %r, drawer %s" % (answer, self.drawer().get("phase")))
        finally:
            self.cancel_tasks(pushed)
            self.nav("drawer-close")
            try:
                plugin_http(self.a.base, token, "DELETE", "/v1/apps/" + pushed)
            except Exception as e:  # noqa: BLE001
                print("  delete %s: %s" % (pushed, e))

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
    ap.add_argument("--cases", default="tabs,badges,apps-button,launcher,composer,pill,drawer,drawer-search,drawer-a11y")
    ap.add_argument("--seed-token-file", help="a bot's token: push --seed-apps test apps for --person before the drawer case")
    ap.add_argument("--seed-apps", type=int, default=0, help="how many test apps to push (copies of RelayLab/MockApps)")
    ap.add_argument("--drawer-widget", default="drawer-cart/dns-cart", help="<app>/<widget>: the interactive widget of the drawer-widget case")
    ap.add_argument("--person-token-file", help="the person's token (the drawer-widget case lists and cancels their tasks; "
                                                "else RELAY_NAV_PERSON_TOKEN; never printed)")
    a = ap.parse_args()
    if "badges" in a.cases and not a.sender_token_file:
        ap.error("the badges case needs --sender-token-file")
    sys.exit(Smoke(a).run())


if __name__ == "__main__":
    main()
