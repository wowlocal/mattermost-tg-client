"""Bot-side seeding for scenarios: the dev bot's Hub cards and apps, and the person's mute, through the dev server's
API, on the mini (the bot token never leaves it; docs/relay-pipeline.md, stage 3).

A scenario asks for it with `q.seed(op, **kw)` (logged as SEED, like SETUP: it prepares or plays the bot's side,
never the person's action under test) or declares `META["seed"] = [{"op": ..., ...}, ...]`, applied before the
scenario's launch. A device takes part when devices.json gives it a `person` (the account it is logged in as).

Ops (each returns the plugin's JSON answer):
  hub_reset                      remove every card of the bot for the person (and unmute the bot)
  hub_post slug title size sizes fields visual live relevance link html template
                                 create or replace a card (after_removal: a card the person removed comes back)
  hub_update slug fields ...     change a card (a new data_rev or html_rev: news for the person)
  hub_remove slug                remove a card as the bot
  hub_list                       the bot's cards for the person: {"widgets": [...], "muted": bool}
  hub_mute muted=bool            the person mutes or unmutes the bot (as the person, as Relay's menu does)
  bot_post message [props] / bot_edit id message / bot_typing
                                 the dev bot posts, edits (a streamed answer) or types in its DM with the person
  scripted_turn threaded=bool   two fixture posts in a QA DM outside the bot's allow-list (scripted_dm lanes)
  widget_template name data caption
                                 the dev bot posts a template widget (an inline Telegram-format card) in its DM
  app_push slug name files icon color
                                 create the app if needed and publish a version ({path: text})
  ui action args timeout         agent control: the bot's `ui_*` command to the person's device, and its answer
  wait seconds                   let the server's event reach the device
  cloud_status                   whether the server offers the person the cloud browser: {"available", "active", ...}
  agent_command action url args timeout_ms task title
                                 the dev bot sends a browser command to the person (the plugin's /v2/commands) and
                                 returns at once with its {"id"}: the bot's turn, e.g. asking to open a page
  agent_result id wait           the command's view once it ends (or `wait` seconds pass): {"state", "result"|"error"}
  agent_cancel id                the bot cancels its command
  call_start name display_name   bob makes a channel with the person and starts a call there (tools/relay-calls-peer.py:
                                 tone and test pattern); returns the channel once bob is connected
  call_stop                      bob leaves that call and its channel is archived

The network conditioner (`q.net("offline" | "slow" | "pass")`): devices.json `net_port` names a port on the mini that
forwards to mmdev and is shared to Mojo; the device's account is logged in through it (`qa.py net login`). The mode
is a file the conditioner (netcond.py, started by `qa.py up`) reads on every connection and chunk.
"""
import base64
import importlib.util
import json
import os
import subprocess
import threading
import time
import urllib.error
import urllib.request
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
QA_HOME = os.environ.get("RELAY_QA_HOME", os.path.expanduser("~/relay-builds/qa"))
NET_DIR = os.path.join(QA_HOME, "net")
SERVER = os.environ.get("RELAY_QA_MM_URL", "http://127.0.0.1:8065")
BOT_ENV = os.path.expanduser(os.environ.get("RELAY_QA_BOT_ENV", "~/.hermes/profiles/relaybrowser/.env"))
BOT_TOKEN_KEY = "RELAY_BROWSER_MM_TOKEN"
# The dev server's seed users' password: the checkout's infra/dev-server/.env (gitignored, so a worktree may lack it),
# else the dev server's own checkout.
PERSON_ENV = next((p for p in (os.environ.get("RELAY_QA_PERSON_ENV", ""), os.path.join(REPO, "infra", "dev-server", ".env"),
                               os.path.expanduser("~/Developer/relay-calls-integration/ios-device/infra/dev-server/.env"))
                   if p and os.path.exists(p)), os.path.join(REPO, "infra", "dev-server", ".env"))
PLUGIN = "/plugins/org.relaychat.browser"
CALL_PEER = os.path.join(REPO, "tools", "relay-calls-peer.py")
CALL_PYTHON = os.environ.get("RELAY_QA_CALLS_PYTHON", os.path.expanduser("~/Developer/relay-calls-integration/media-probe-venv/bin/python"))


def _env_value(path, key):
    try:
        for line in open(path):
            if line.startswith(key + "="):
                return line.split("=", 1)[1].strip().strip('"').strip("'")
    except OSError:
        pass
    return None


def _hub_bot():
    spec = importlib.util.spec_from_file_location("relay_hub_bot", os.path.join(REPO, "tools", "relay-hub-bot.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class SeedError(AssertionError):
    pass


class Seeder:
    def __init__(self, device_name, device_cfg):
        self.name = device_name
        self.cfg = device_cfg
        self.person = device_cfg.get("person")
        self._bot = None
        self._target = None
        self._person_token = None
        self._call = None

    # --- plumbing -------------------------------------------------------------------------------------------------
    def _request(self, method, path, token, body=None, timeout=20):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(SERVER + path, data=data, method=method, headers={
            "Authorization": "Bearer " + token, "Content-Type": "application/json", "X-Requested-With": "XMLHttpRequest"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                raw = r.read()
                return r.status, (json.loads(raw) if raw else {})
        except urllib.error.HTTPError as e:
            try:
                return e.code, json.loads(e.read() or b"{}")
            except ValueError:
                return e.code, {}

    def _bot_token(self):
        token = _env_value(BOT_ENV, BOT_TOKEN_KEY)
        if not token:
            raise SeedError("no dev bot token (%s in %s)" % (BOT_TOKEN_KEY, BOT_ENV))
        return token

    def _use_bot(self):
        """Points relay-hub-bot's Hermes tool layer at this device's person (once)."""
        if not self.person:
            raise SeedError("device %s has no person in devices.json: nothing to seed" % self.name)
        if self._bot is None:
            self._bot = _hub_bot()
        token = self._bot_token()
        if self._target is None:
            user, channel, problem = self._bot.resolve_target(SERVER, token, self.person, "dm")
            if problem:
                raise SeedError("seed target: %s" % problem)
            self._target = (user, channel)
        self._bot.use_target(SERVER, token, self._target[0], self._target[1])
        return self._bot

    def _person(self):
        if self._person_token is None:
            password = _env_value(PERSON_ENV, "SEED_USER_PASSWORD")
            if not password:
                raise SeedError("no SEED_USER_PASSWORD in %s" % PERSON_ENV)
            body = json.dumps({"login_id": self.person, "password": password}).encode()
            req = urllib.request.Request(SERVER + "/api/v4/users/login", data=body, method="POST",
                                         headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=20) as r:
                self._person_token = r.headers.get("Token")
        return self._person_token

    def _tool(self, name, args):
        bot = self._use_bot()
        fn = {"post": bot.hub.relay_hub_post, "update": bot.hub.relay_hub_update, "remove": bot.hub.relay_hub_remove,
              "list": bot.hub.relay_hub_list}[name]
        return json.loads(fn(args))

    # --- ops ------------------------------------------------------------------------------------------------------
    def op(self, _op, **kw):
        # `_op`, not `name`: app_push takes a `name` of its own
        fn = getattr(self, "op_" + _op, None)
        if fn is None:
            raise SeedError("unknown seed op %r" % _op)
        return fn(**kw)

    def op_hub_list(self):
        out = self._tool("list", {})
        return {"ok": out.get("ok", True), "widgets": out.get("widgets", []), "muted": out.get("muted", False),
                "slugs": [w.get("slug") for w in out.get("widgets", [])]}

    def op_hub_reset(self):
        self.op_hub_mute(muted=False)
        removed = []
        for w in self.op_hub_list()["widgets"]:
            r = self._tool("remove", {"slug": w["slug"]})
            if r.get("ok"):
                removed.append(w["slug"])
        return {"ok": True, "removed": removed}

    def op_hub_post(self, slug, title=None, size="s", sizes=None, fields=None, visual=None, live=None, relevance=None,
                    link=None, html=None, template=None, expires_in=None):
        args = {"slug": slug, "size": size, "after_removal": True}
        for k, v in (("title", title), ("sizes", sizes), ("fields", fields), ("visual", visual), ("live", live),
                     ("relevance", relevance), ("link", link), ("html", html), ("expires_in", expires_in)):
            if v is not None:
                args[k] = v
        if html is None:
            args["template"] = template or "stat"
        out = self._tool("post", args)
        if not out.get("ok"):
            raise SeedError("hub_post %s: %s" % (slug, json.dumps(out, ensure_ascii=False)[:300]))
        return out

    def op_hub_update(self, slug, **kw):
        out = self._tool("update", dict(kw, slug=slug))
        if not out.get("ok"):
            raise SeedError("hub_update %s: %s" % (slug, json.dumps(out, ensure_ascii=False)[:300]))
        return out

    def op_hub_remove(self, slug):
        return self._tool("remove", {"slug": slug})

    # --- home cards (docs/relay-home-widgets.md): the bot's relay_home_widget_* tools, as Hermes runs them -----------
    def _home(self, name, args):
        self._use_bot()
        from relay_browser import home_widgets  # the Hub helper put the Hermes plugin on sys.path
        fn = {"post": home_widgets.relay_home_widget_post, "update": home_widgets.relay_home_widget_update,
              "remove": home_widgets.relay_home_widget_remove, "list": home_widgets.relay_home_widget_list}[name]
        return json.loads(fn(args))

    def op_home_post(self, slug, title, template, fields, visual=None, link=None, stale_after=None, expires_in=None,
                     announce=None, live=None):
        args = {"slug": slug, "title": title, "template": template, "fields": fields, "after_removal": True}
        for k, v in (("visual", visual), ("link", link), ("stale_after", stale_after), ("expires_in", expires_in),
                     ("announce", announce), ("live", live)):
            if v is not None:
                args[k] = v
        out = self._home("post", args)
        if not out.get("ok"):
            raise SeedError("home_post %s: %s" % (slug, json.dumps(out, ensure_ascii=False)[:300]))
        return out

    def op_home_post_raw(self, body):
        """POST /v1/home/widgets as the bot straight to the server (no Hermes plugin in between): what the server
        itself answers, e.g. its refusal of a live binding (HOME-010)."""
        self._use_bot()
        payload = dict(body, user_id=self._target[0], channel_id=self._target[1])
        status, answer = self._request("POST", PLUGIN + "/v1/home/widgets", self._bot_token(), payload)
        return {"status": status, "body": answer}

    def op_home_update(self, slug, **kw):
        out = self._home("update", dict(kw, slug=slug))
        if not out.get("ok"):
            raise SeedError("home_update %s: %s" % (slug, json.dumps(out, ensure_ascii=False)[:300]))
        return out

    def op_home_remove(self, slug):
        return self._home("remove", {"slug": slug})

    def op_home_list(self):
        out = self._home("list", {})
        cards = out.get("cards", [])
        return {"ok": out.get("ok", False), "cards": cards, "slugs": [c.get("slug") for c in cards],
                "removed_by_person": out.get("removed_by_person", [])}

    def op_home_reset(self):
        """Every home card of the bot for the person removed (the scenario's clean start)."""
        removed = []
        for slug in self.op_home_list()["slugs"]:
            if self._home("remove", {"slug": slug}).get("removed"):
                removed.append(slug)
        return {"ok": True, "removed": removed}

    def op_home_person_list(self):
        """The person's own view of their home cards (GET /v1/home as the person, what Relay and the widget read)."""
        status, body = self._request("GET", PLUGIN + "/v1/home", self._person())
        if status != 200:
            raise SeedError("home_person_list: HTTP %s %s" % (status, body))
        return dict(body, ok=True)

    def op_dm_posts(self, n=5):
        """The newest `n` posts of the bot's DM with the person (the bot's answers in a real-model flow), newest
        first: [{"user": "bot"|"person", "message", "props"}]."""
        self._use_bot()
        user, channel = self._target
        status, page = self._request("GET", "/api/v4/channels/%s/posts?per_page=%d" % (channel, int(n)),
                                     self._bot_token())
        if status != 200:
            raise SeedError("dm_posts: HTTP %s" % status)
        posts = [page["posts"][i] for i in page.get("order", [])]
        return {"ok": True, "posts": [{"user": "person" if p.get("user_id") == user else "bot",
                                       "message": p.get("message", ""), "props": p.get("props") or {},
                                       "create_at": p.get("create_at")} for p in posts]}

    def op_bot_post(self, message, props=None, root_id=None):
        """The dev bot posts `message` in its DM with the person (the floating otter's «speaking»); {"id"}. `props`: the
        post's props (e.g. `relay_progress`, the progress block Hermes' plugin sets on its turn's post)."""
        self._use_bot()
        _, channel = self._target
        post = {"channel_id": channel, "message": message}
        if root_id:
            post["root_id"] = root_id
        if props:
            post["props"] = props
        status, body = self._request("POST", "/api/v4/posts", self._bot_token(), post)
        if status // 100 != 2:
            raise SeedError("bot_post: HTTP %s %s" % (status, body))
        return {"ok": True, "id": body.get("id")}

    def op_scripted_turn(self, threaded):
        """A pair of posts in a QA DM that no live model answers. The test scripts both sides."""
        if not self.cfg.get("scripted_dm") or not (self.person or "").startswith("qa-"):
            raise SeedError("scripted turns require a dedicated QA account outside the dev bot's allow-list")
        self._use_bot()
        _, channel = self._target
        root = self.op_person_post(channel=channel, message="QA topic " + uuid.uuid4().hex[:8])
        # Let the client's subscription to that root precede the reply.
        time.sleep(1.0)
        self.op_bot_post("QA answer " + uuid.uuid4().hex[:8], root_id=root["id"] if threaded else None)
        return {"ok": True, "channel": channel}

    def op_widget_template(self, name, data, caption, **kw):
        """The dev bot posts a template widget (Telegram-format inline card; relay_widget_template, as Hermes runs it)
        in its DM with the person: {"ok", "post_id"} (no snapshot, no phone report)."""
        self._use_bot()
        from relay_browser import widget_templates
        def receipt(result):
            if isinstance(result, dict) and "text_summary" in result:
                result = result["text_summary"]
            out = json.loads(result) if isinstance(result, str) else result
            if not out.get("ok") or not out.get("post_id"):
                raise SeedError("widget_template %s: no post (%s)" % (name, out.get("error")))
            return out

        out = receipt(widget_templates.relay_widget_template(dict(kw, name=name, data=data, caption=caption, snapshot=False)))
        if out.get("already_posted"):
            # The template tool coalesces identical static cards for ten minutes. A test needs
            # its own newly posted fixture, even when a previous test used the same calculator.
            # Post the exact render via the widget API without changing the tool's cache or caption.
            from relay_browser import widgets
            if kw:
                raise SeedError("the template tool reused a previous post with custom options")
            built = widget_templates.build(name, data, caption)
            if not built.get("ok"):
                raise SeedError("could not render the repeated %s fixture" % name)
            fields = ("html", "caption", "public_data", "chat_data", "allow_queries", "queries")
            post = {k: built[k] for k in fields if k in built}
            repeat = receipt(widgets.relay_widget_post(dict(post, snapshot=False, _report=False)))
            if repeat.get("already_posted") or repeat["post_id"] == out["post_id"]:
                raise SeedError("the repeated %s fixture has no new post" % name)
            out = repeat
        return {"ok": True, "post_id": out["post_id"]}

    def op_bot_edit(self, id, message):
        """The dev bot edits its post (Hermes streams an answer by editing it)."""
        self._use_bot()
        status, body = self._request("PUT", "/api/v4/posts/%s/patch" % id, self._bot_token(), {"message": message})
        if status // 100 != 2:
            raise SeedError("bot_edit: HTTP %s %s" % (status, body))
        return {"ok": True}

    def op_bot_typing(self):
        """The dev bot is typing in its DM with the person (as Hermes while it works)."""
        self._use_bot()
        _, channel = self._target
        status, body = self._request("POST", "/api/v4/users/%s/typing" % self._bot_user_id(), self._bot_token(), {"channel_id": channel})
        if status // 100 != 2:
            raise SeedError("bot_typing: HTTP %s %s" % (status, body))
        return {"ok": True}

    def op_hub_mute(self, muted):
        self._use_bot()
        status, body = self._request("PUT", PLUGIN + "/v1/hub/mute", self._person(),
                                     {"bot": self._bot_user_id(), "muted": bool(muted)})
        if status // 100 != 2:
            raise SeedError("hub_mute %s: HTTP %s %s" % (muted, status, body))
        return {"ok": True}

    def _bot_user_id(self):
        status, me = self._request("GET", "/api/v4/users/me", self._bot_token())
        if status != 200:
            raise SeedError("bot token: HTTP %s" % status)
        return me["id"]

    def op_app_push(self, slug, name, files, icon="🧪", color="#4a90e2"):
        user, channel = self._use_bot() and self._target
        token = self._bot_token()
        status, listed = self._request("GET", PLUGIN + "/v1/apps?user_id=" + user, token)
        apps = listed.get("apps", []) if isinstance(listed, dict) else (listed or [])
        app = next((a for a in apps if a.get("slug") == slug or a.get("id") == slug), None)
        if app is None:
            status, app = self._request("POST", PLUGIN + "/v1/apps", token, {
                "user_id": user, "channel_id": channel, "slug": slug, "name": name, "icon": icon, "color": color})
            if "id" not in (app or {}):
                raise SeedError("app_push %s: HTTP %s %s" % (slug, status, app))
        encoded = {k: base64.b64encode(v.encode()).decode() for k, v in files.items()}
        status, pushed = self._request("POST", PLUGIN + "/v1/apps/%s/versions" % app["id"], token,
                                       {"files": encoded, "message": "relay_qa seed"})
        if status // 100 != 2:
            raise SeedError("app_push %s version: HTTP %s %s" % (slug, status, pushed))
        return {"ok": True, "app": app["id"]}

    def op_drawer_apps(self):
        """The Apps drawer's test apps (fixtures/drawer-apps: four tap counters and pulses, status and reading tiles, and
        the interactive DNS cart past the first four, in that order) published for the person, so DRAWER-F2 needs no
        other agent's account. Already published apps get the fixture's files again (a new version)."""
        here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "drawer-apps")
        with open(os.path.join(here, "order.json")) as f:
            order = json.load(f)
        pushed = []
        for slug in order:
            with open(os.path.join(here, slug + ".json")) as f:
                rec = json.load(f)
            files = {k: base64.b64decode(v).decode("utf-8") for k, v in rec["files"].items()}
            self.op_app_push(slug, rec["name"], files, icon=rec.get("icon") or "🧪", color=rec.get("color") or "#4a90e2")
            pushed.append(slug)
        return {"ok": True, "apps": pushed}

    def op_saved_clear(self):
        """The person's Saved Messages (their self-DM) emptied on the server: every post deleted as the person."""
        token = self._person()
        status, me = self._request("GET", "/api/v4/users/me", token)
        if status != 200:
            raise SeedError("saved_clear: users/me HTTP %s" % status)
        status, channel = self._request("POST", "/api/v4/channels/direct", token, [me["id"], me["id"]])
        if status // 100 != 2 or "id" not in (channel or {}):
            raise SeedError("saved_clear: self-DM HTTP %s %s" % (status, channel))
        deleted = 0
        for _ in range(20):
            status, page = self._request("GET", "/api/v4/channels/%s/posts?per_page=200" % channel["id"], token)
            ids = list((page or {}).get("order") or [])
            if status != 200 or not ids:
                break
            for post_id in ids:
                s, _ = self._request("DELETE", "/api/v4/posts/" + post_id, token)
                if s // 100 == 2:
                    deleted += 1
        return {"ok": True, "deleted": deleted}

    def op_ui(self, action, args=None, timeout=20.0, origin_device=None):
        """Agent control (docs/relay-agent-control.md): the dev bot sends a `ui_*` command to this device's person in
        their DM, through the plugin, as Hermes's relay_settings_* / relay_navigate / relay_screen_current do, and
        waits for the device's answer. Returns the command's view: {"state", "result" | "error"}."""
        import uuid
        self._use_bot()
        token = self._bot_token()
        user, channel = self._target
        body = {"id": str(uuid.uuid4()), "user_id": user, "channel_id": channel, "action": action,
                "args": dict(args or {}), "timeout_ms": int(float(timeout) * 1000)}
        if origin_device:
            body["args"]["origin_device"] = origin_device
        status, view = self._request("POST", PLUGIN + "/v2/commands?wait=20", token, body, timeout=30)
        deadline = time.time() + float(timeout) + 10
        while status == 202 and time.time() < deadline:
            status, view = self._request("GET", PLUGIN + "/v2/commands/%s?wait=20" % body["id"], token, timeout=30)
        if status not in (200, 202):
            raise SeedError("ui %s: HTTP %s %s" % (action, status, view))
        return view

    def op_person_post(self, message, channel=None, root_id="", team="engineering", channel_name="town-square"):
        """A post as the device's person (the story's starting state: a thread to navigate to). Returns {"id"}."""
        token = self._person()
        if not channel:
            status, team_obj = self._request("GET", "/api/v4/teams/name/%s" % team, token)
            status, ch = self._request("GET", "/api/v4/teams/%s/channels/name/%s" % (team_obj.get("id", ""), channel_name), token)
            channel = ch.get("id", "")
        status, post = self._request("POST", "/api/v4/posts", token, {"channel_id": channel, "message": message, "root_id": root_id or ""})
        if status not in (200, 201):
            raise SeedError("person_post: HTTP %s %s" % (status, post))
        return {"id": post["id"], "channel_id": channel}

    def op_person_delete(self, post_id):
        """Deletes a post as the device's person (a thread that is gone)."""
        status, out = self._request("DELETE", "/api/v4/posts/%s" % post_id, self._person())
        return {"status": status}

    def op_person_channel(self, name, display_name, team="engineering"):
        """A public channel the person creates (the story's own room, e.g. for service messages): {"id", "display_name"}."""
        token = self._person()
        status, team_obj = self._request("GET", "/api/v4/teams/name/%s" % team, token)
        status, ch = self._request("POST", "/api/v4/channels", token, {"team_id": team_obj.get("id", ""), "name": name,
                                                                       "display_name": display_name, "type": "O"})
        if status not in (200, 201):
            raise SeedError("person_channel: HTTP %s %s" % (status, ch))
        return {"id": ch["id"], "display_name": ch.get("display_name")}

    def op_person_archive_channel(self, channel):
        """The person archives a channel they made (the story's room goes when the story ends)."""
        status, out = self._request("DELETE", "/api/v4/channels/%s" % channel, self._person())
        return {"status": status}

    JOINER = "qa-rc3-misc-joiner"

    def _joiner(self, team="engineering"):
        """A member of the dev server's own for join/leave stories (never one of the seed users): made once through the
        server's open sign-up, with the seed users' password; added to `team` once. Returns (token, user id)."""
        password = _env_value(PERSON_ENV, "SEED_USER_PASSWORD")
        if not password:
            raise SeedError("no SEED_USER_PASSWORD in %s" % PERSON_ENV)

        def login():
            body = json.dumps({"login_id": self.JOINER, "password": password}).encode()
            req = urllib.request.Request(SERVER + "/api/v4/users/login", data=body, method="POST",
                                         headers={"Content-Type": "application/json"})
            try:
                with urllib.request.urlopen(req, timeout=20) as r:
                    return r.headers.get("Token"), json.loads(r.read())
            except urllib.error.HTTPError:
                return None, None

        token, me = login()
        if token is None:
            req = urllib.request.Request(SERVER + "/api/v4/users", method="POST", headers={"Content-Type": "application/json"},
                                         data=json.dumps({"username": self.JOINER, "password": password, "first_name": "Joiner",
                                                          "last_name": "QA", "email": self.JOINER + "@example.com"}).encode())
            try:
                urllib.request.urlopen(req, timeout=20).read()
            except urllib.error.HTTPError as e:
                raise SeedError("joiner sign-up: HTTP %s %s" % (e.code, e.read()[:200]))
            token, me = login()
            if token is None:
                raise SeedError("joiner: cannot log in after sign-up")
        status, team_obj = self._request("GET", "/api/v4/teams/name/%s" % team, token)
        if status != 200:
            # The team does not take members on their own (allow_open_invite off): the person adds them, as a member may.
            status, team_obj = self._request("GET", "/api/v4/teams/name/%s" % team, self._person())
            status, out = self._request("POST", "/api/v4/teams/%s/members" % team_obj.get("id", ""), self._person(),
                                        {"team_id": team_obj.get("id", ""), "user_id": me["id"]})
            if status not in (200, 201):
                raise SeedError("joiner: join team %s: HTTP %s %s" % (team, status, out))
        return token, me["id"]

    def op_joiner_join_leave(self, channel, pause=1.5):
        """Another member joins the channel and leaves it again: Mattermost's system_join_channel and
        system_leave_channel posts, as the person's app syncs them."""
        token, user_id = self._joiner()
        self._request("DELETE", "/api/v4/channels/%s/members/%s" % (channel, user_id), token)
        status, out = self._request("POST", "/api/v4/channels/%s/members" % channel, token, {"user_id": user_id})
        if status not in (200, 201):
            raise SeedError("joiner: join channel: HTTP %s %s" % (status, out))
        time.sleep(float(pause))
        status, out = self._request("DELETE", "/api/v4/channels/%s/members/%s" % (channel, user_id), token)
        if status not in (200, 201):
            raise SeedError("joiner: leave channel: HTTP %s %s" % (status, out))
        return {"ok": True, "user": self.JOINER}

    def op_member_mark_unread(self, channel):
        """The person's channel member `mark_unread` on the server (all | mention)."""
        status, me = self._request("GET", "/api/v4/users/me", self._person())
        status, member = self._request("GET", "/api/v4/channels/%s/members/%s" % (channel, me.get("id", "")), self._person())
        return {"mark_unread": (member.get("notify_props") or {}).get("mark_unread")}

    def op_channel_id(self, team="engineering", channel_name="town-square"):
        """A channel's id by team and name (two teams both have Town Square: `~town-square` alone is ambiguous)."""
        token = self._person()
        status, team_obj = self._request("GET", "/api/v4/teams/name/%s" % team, token)
        status, ch = self._request("GET", "/api/v4/teams/%s/channels/name/%s" % (team_obj.get("id", ""), channel_name), token)
        return {"id": ch.get("id"), "display_name": ch.get("display_name")}

    def op_person_notify_props(self):
        """The person's account notify_props on the server (what Settings ▸ Уведомления ▸ Push shows)."""
        status, me = self._request("GET", "/api/v4/users/me", self._person())
        return {"notify_props": me.get("notify_props") or {}, "id": me.get("id")}

    def op_dm_posts(self, n=10, since_ms=0):
        """The newest posts in the person's DM with the bot (topics included), newest first, read as the person:
        [{id, user_id, mine, message, root_id, props, file_ids, type, create_at}] (agent control: what the sheet sent,
        with its relay_context)."""
        self._use_bot()
        user, channel = self._target
        token = self._person()
        status, me = self._request("GET", "/api/v4/users/me", token)
        path = "/api/v4/channels/%s/posts?per_page=%d" % (channel, int(n))
        if since_ms:
            path += "&since=%d" % int(since_ms)
        status, page = self._request("GET", path, token)
        posts = (page or {}).get("posts") or {}
        order = list((page or {}).get("order") or sorted(posts, key=lambda k: -posts[k].get("create_at", 0)))
        out = []
        for pid in order:
            p = posts.get(pid) or {}
            out.append({"id": pid, "user_id": p.get("user_id"), "mine": p.get("user_id") == me.get("id"),
                        "message": p.get("message"), "root_id": p.get("root_id"), "props": p.get("props") or {},
                        "file_ids": p.get("file_ids") or [], "type": p.get("type"), "create_at": p.get("create_at")})
        out.sort(key=lambda p: -(p.get("create_at") or 0))
        return {"ok": status == 200, "posts": out, "channel_id": channel}

    def op_server_time(self):
        """The server's clock in ms (a `since` mark for dm_posts)."""
        status, ping = self._request("GET", "/api/v4/system/ping?get_server_status=false", self._person())
        return {"ms": int(time.time() * 1000)}

    # --- the bot's browser commands (docs/relay-consent-alert.md) ------------------------------------------------
    def op_cloud_status(self):
        """Check the person's cloud eligibility before making a browser request."""
        status, body = self._request("GET", PLUGIN + "/v2/cloud/settings", self._person())
        if status != 200:
            raise SeedError("cloud_status: HTTP %s" % status)
        return {"ok": True, "active": bool(body.get("active")), "available": bool(body.get("available")),
                "allowed": bool(body.get("allowed")), "enabled": bool(body.get("enabled")),
                "reachable": bool(body.get("reachable"))}

    def op_agent_command(self, action="open", url=None, args=None, timeout_ms=90000, task=None, title=None, id=None):
        self._use_bot()
        user, channel = self._target
        body = {"id": id or str(uuid.uuid4()), "user_id": user, "channel_id": channel, "action": action,
                "args": dict(args or {}, **({"url": url} if url else {})), "timeout_ms": int(timeout_ms)}
        if task:
            body["task"] = task
        if title:
            body["task_title"] = title
        status, view = self._request("POST", PLUGIN + "/v2/commands?wait=0", self._bot_token(), body)
        if status not in (200, 202):
            raise SeedError("agent_command %s: HTTP %s %s" % (action, status, json.dumps(view)[:300]))
        return dict(view, id=body["id"], http=status)

    def op_agent_result(self, id, wait=30.0):
        deadline = time.time() + float(wait)
        while True:
            left = max(0, min(20, int(deadline - time.time())))
            status, view = self._request("GET", PLUGIN + "/v2/commands/%s?wait=%d" % (id, left), self._bot_token(),
                                         timeout=left + 10)
            if status == 200 and view.get("state") in ("done", "expired"):
                return dict(view, http=status)
            if time.time() >= deadline:
                return dict(view, http=status, pending=True)
            if status not in (200, 202) or left == 0:
                time.sleep(1.0)

    def op_agent_cancel(self, id):
        status, view = self._request("POST", PLUGIN + "/v2/commands/%s/cancel" % id, self._bot_token())
        return dict(view, http=status)

    # --- a call with somebody in it -------------------------------------------------------------------------------
    def _call_peer(self, *args, **kw):
        env = dict(os.environ, RELAY_DEV_ENV=PERSON_ENV)
        return subprocess.Popen([CALL_PYTHON, CALL_PEER, "--user", "bob"] + list(args), env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, **kw)

    def _call_control(self):
        return os.path.join(QA_HOME, "call-peer-%s.fifo" % self.name)

    @staticmethod
    def _call_event(process, name):
        for line in process.stdout:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if event.get("event") == name:
                return event
        return None

    def op_call_start(self, name, display_name, seconds=300):
        if not os.path.exists(CALL_PYTHON):
            raise SeedError("call_start needs the venv with livekit (%s)" % CALL_PYTHON)
        self.op_call_stop()
        made = self._call_peer("channel-create", name, "--members", self.person, "--display-name", display_name)
        channel = self._call_event(made, "channel")
        made.wait()
        if not channel:
            raise SeedError("call_start: bob could not make the channel %s" % name)
        out = {"id": channel["channel_id"], "display_name": display_name}
        log = os.path.join(QA_HOME, "call-peer-%s.jsonl" % self.name)
        process = self._call_peer("--out", log, "channel", name, "--camera", "--duration", str(int(seconds)),
                                  "--control", self._call_control())
        self._call = (process, out["id"])
        if not self._call_event(process, "connected"):
            self.op_call_stop()
            raise SeedError("call_start: bob did not connect (%s)" % log)
        threading.Thread(target=lambda: [None for _ in process.stdout], daemon=True).start()
        return out

    def op_call_stop(self):
        if self._call:
            process, channel = self._call
            self._call = None
            # bob ends the call himself: in an archived channel nobody can end it any more, and bob's next cleanup fails.
            try:
                control = os.open(self._call_control(), os.O_WRONLY | os.O_NONBLOCK)
                os.write(control, b"end\n")
                os.close(control)
                process.wait(10)
            except (OSError, subprocess.TimeoutExpired):
                process.terminate()
                try:
                    process.wait(10)
                except subprocess.TimeoutExpired:
                    process.kill()
            self.op_person_archive_channel(channel)
        return {"ok": True}

    def op_wait(self, seconds=2.0):
        time.sleep(float(seconds))
        return {"ok": True}

    def person_login(self):
        port = self.cfg.get("net_port")
        server = "http://127.0.0.1:%d" % port if port else SERVER
        password = _env_value(PERSON_ENV, "SEED_USER_PASSWORD")
        if not password:
            raise SeedError("no SEED_USER_PASSWORD in %s" % PERSON_ENV)
        return server, self.person, password

    # --- the network conditioner ----------------------------------------------------------------------------------
    def net(self, mode):
        if mode not in ("pass", "offline", "slow"):
            raise SeedError("net mode is pass, offline or slow")
        if not self.cfg.get("net_port"):
            raise SeedError("device %s has no net_port in devices.json (its account is not behind the conditioner)"
                            % self.name)
        os.makedirs(NET_DIR, exist_ok=True)
        with open(os.path.join(NET_DIR, "%s.mode" % self.cfg["net_port"]), "w") as f:
            f.write(mode + "\n")
        return {"ok": True, "mode": mode}
