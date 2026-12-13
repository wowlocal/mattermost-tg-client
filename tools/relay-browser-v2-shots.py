#!/usr/bin/env python3
"""Relay browser v2 (docs/relay-browser-v2.md): drives the gallery's recommended scenarios on a simulator against local
stand-ins (tools/relay-browser-v2-fixtures, served on 127.0.0.1:8895), checks what the debug remote reports and takes
the screenshots that go beside the lab's `rec-*` renders. Runs on the base build too (the "before" shots): checks that
need Phase 1 are reported, not fatal.

    set -a; . ~/.hermes/profiles/relaybrowser/.env; set +a
    RELAY_BROWSER_MM_URL=$MATTERMOST_URL RELAY_BROWSER_MM_TOKEN=<bot token> \\
    tools/relay-browser-v2-shots.py --user <person id> --channel <DM id> --udid <sim> --axe <axe> --out DIR [--label after]

Scenarios (each a task with a Russian title, so the agent's words are Russian):
  dns    open the shop, click «В корзину» (the shop takes ~2.5 s, so the step's label and the dock are on screen)
  mfa    open the booking form, hand the code field over (spotlight, «Ваш ход»), the person types it and taps Done,
         the agent confirms, a tap on the page pauses the agent («Страница у вас · Продолжить»), resume
  tabs   Phase 3 (3.1): two agent pages (МИД needs the person, DNS waits), two background tabs (DHL, Roveband), one
         minimized browser of the person's; ⧉ on the МИД page opens the overview (rec-tabs, the expanded island over it);
         ✕ on a background card, a tap on the DNS card watches it
  island Phase 3 (3.2): over the chat, the compact island while DNS works (rec-dns-4), the expanded one for the МИД
         request (rec-mfa-3; clear of the back button), its tap opens the page; with only background tabs, «🌐 ▶2»
         (st-bg-island)
  start  the Apps tab's Browser tile: the Relay hub (lab `start-relay-dark` / `-light`): «Сейчас идёт» with the
         needs-you card first, «Избранное» and its «Изменить» (move, remove, saved), «Из ваших чатов» (links carol
         posts in a channel for the run, deleted after) and «Все», «Попросить …» (a chip opens the bot's chat with the
         request typed in), «Приложения»; no keyboard
  start-typing  the same page, «dns» typed into the bottom address field (lab `start-relay-typing`): «Сайты»,
         «Попросить … · dns-shop.ru», «Из ваших чатов», «Поиск»
  activity  the Live Activity (docs/relay-live-activity.md, phase A): it starts with a task in the foreground; Relay
         backgrounded (home) → paused, the Dynamic Island's compact and expanded shots and the lock screen's; a
         hand-over → needs you (the local notification replaced), island and lock screen; the chat's done post →
         done (ended, left on the lock screen); made-up confirm / in-the-cloud / background-only contents for the
         island; the details setting on the lock screen. Leaves the simulator unlocked with Relay in front.
  activity-push  the Live Activity's server pushes (phase B; browser plugin 0.17.0 and calls plugin 0.3.0 with an APNs
         key on the dev server): the activity registers its push token; Relay goes to the background and is killed
         (`simctl terminate`); the bot's progress post (a step, priority 5), a hand-over (needs you, priority 10, the
         alert) and the done post with the answer (the end) reach the island and the lock screen through sandbox
         APNs; the dev server's log (RELAY_DEV_CONTAINER, default mmdev-mattermost-1) shows APNs' 200s.
"""
import argparse, functools, http.server, re, importlib.util, json, os, socket, subprocess, sys, threading, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("smoke", os.path.join(HERE, "relay-agent-browser-smoke.py"))
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)

PORT = 8895
BASE = f"http://127.0.0.1:{PORT}"
# Phase 3's own pages (dhl, roveband, github), served from this checkout by the script (8895 may serve another one).
PORT3 = 8896
BASE3 = f"http://127.0.0.1:{PORT3}"


def serve_fixtures():
    try:
        with socket.create_connection(("127.0.0.1", PORT), timeout=0.5):
            return
    except OSError:
        pass
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=os.path.join(HERE, "relay-browser-v2-fixtures"))
    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *args):
            pass
    handler = functools.partial(Quiet, directory=os.path.join(HERE, "relay-browser-v2-fixtures"))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()


def serve_phase3_fixtures():
    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *args):
            pass
    try:
        server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT3), functools.partial(Quiet, directory=os.path.join(HERE, "relay-browser-v2-fixtures")))
    except OSError:
        return
    threading.Thread(target=server.serve_forever, daemon=True).start()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--user", required=True)
    p.add_argument("--channel", required=True)
    p.add_argument("--udid", required=True)
    p.add_argument("--axe", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--label", default="after")
    p.add_argument("--only", default="dns,confirm,mfa,done,bar,start,start-typing")
    a = p.parse_args()
    base = os.environ["RELAY_BROWSER_MM_URL"]
    token = os.environ["RELAY_BROWSER_MM_TOKEN"]
    os.makedirs(a.out, exist_ok=True)
    serve_fixtures()
    serve_phase3_fixtures()
    checks = []

    def check(name, ok, detail=""):
        checks.append({"name": name, "ok": bool(ok), "detail": str(detail)[:400]})
        print(("  ok   " if ok else "  FAIL ") + name + ("" if ok else f"  ({str(detail)[:200]})"))

    def cmd(action, args=None, task=None, title=None, timeout=60):
        out = smoke.command(base, token, a.user, a.channel, action, args or {}, timeout=timeout, task=task, title=title)
        print(f"  {task or '-'} {action}: ok={out.get('ok')} {out.get('error') or ''} ({out.get('_seconds')} s)")
        return out

    def state(what="state", **kw):
        """The debug remote's agent-browser command (each key=value its own argument); its state."""
        out = subprocess.run([sys.executable, os.path.join(HERE, "relay-remote.py"), a.udid, "agent-browser", "do=" + what] +
                             [f"{k}={v}" for k, v in kw.items()], capture_output=True, text=True)
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"error": out.stderr.strip() or out.stdout.strip()}
        extra = result.get("extra", {})
        if not result.get("ok"):
            extra["error"] = result.get("error")
            print(f"  remote do={what}: {extra['error']}")
        return extra

    def remote(action, **kw):
        """Another debug remote action (`bgtabs`); its extra."""
        out = subprocess.run([sys.executable, os.path.join(HERE, "relay-remote.py"), a.udid, action] + [f"{k}={v}" for k, v in kw.items()], capture_output=True, text=True)
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"error": out.stderr.strip() or out.stdout.strip()}
        extra = result.get("extra", {})
        if not result.get("ok"):
            extra["error"] = result.get("error")
            print(f"  remote {action} {kw.get('do', '')}: {extra['error']}")
        return extra

    def island():
        return state().get("island") or {}

    def background_tabs():
        """DHL and Roveband as an app's background tabs (kept, not audio: an audio tab needs the app's tap)."""
        remote("bgtabs", **{"do": "stop-all"})
        for app, name, url, label in (("roveband", "radio", BASE3 + "/roveband.html", "Roveband"), ("dhl", "track", BASE3 + "/dhl.html", "DHL")):
            out = remote("bgtabs", **{"do": "open", "app": app, "name": name, "url": url, "label": label})
            check(f"background tab {label} opened", not out.get("error"), out.get("error"))

    def shot(name):
        smoke.screenshot(a.udid, os.path.join(a.out, f"{a.label}-{name}.png"))

    def key(task):
        for k in state().get("taskKeys") or []:
            if str(k).endswith("/" + task):
                return k
        return task

    def tap(x, y):
        subprocess.run([a.axe, "tap", "-x", str(int(x)), "-y", str(int(y)), "--udid", a.udid], capture_output=True)

    def index_of(observation, needle):
        for line in (observation or "").splitlines():
            if needle in line and line.lstrip().startswith("["):
                try:
                    return int(line.strip()[1:line.strip().index("]")])
                except ValueError:
                    continue
        return None

    def open_page(url, task, title):
        """The task's first open; answers the bot's permission prompt (Always Allow) if one comes up."""
        job = smoke.background(lambda: cmd("open", {"url": url}, task=task, title=title))
        for _ in range(20):
            time.sleep(1.0)
            if not job.alive():
                break
            if state("allow-always").get("error") is None:
                break
        return job.join(90) or {}

    only = set(a.only.split(","))
    seeded = []

    def axe(*args):
        return subprocess.run([a.axe, *args, "--udid", a.udid], capture_output=True, text=True)

    def appearance(mode=None):
        """The simulator's light or dark appearance (Relay's theme follows it); the current one without `mode`."""
        if mode is None:
            out = subprocess.run(["xcrun", "simctl", "ui", a.udid, "appearance"], capture_output=True, text=True)
            return out.stdout.strip() or "light"
        subprocess.run(["xcrun", "simctl", "ui", a.udid, "appearance", mode], capture_output=True)

    def seed_chat_links():
        """Phase 3 (3.3): carol posts three link messages in one of her channels (deleted at the end), so «Из ваших
        чатов» has the lab's rows. carol's password: the dev server's seed file, never printed."""
        env_path = os.path.expanduser("~/Developer/relay-calls-integration/ios-device/infra/dev-server/.env")
        try:
            env = dict(l.strip().split("=", 1) for l in open(env_path) if "=" in l and not l.startswith("#"))
        except OSError as e:
            check("start: carol's seed password is readable", False, e)
            return
        status, _ = 0, None
        req = urllib.request.Request(base.rstrip("/") + "/api/v4/users/login", method="POST",
                                     data=json.dumps({"login_id": "carol", "password": env.get("SEED_USER_PASSWORD", "")}).encode(),
                                     headers={"Content-Type": "application/json"})
        try:
            carol = urllib.request.urlopen(req, timeout=20).headers["Token"]
        except Exception as e:
            check("start: carol logs in to seed chat links", False, type(e).__name__)
            return
        status, teams = smoke.http(base, carol, "GET", "/api/v4/users/me/teams")
        channel = None
        for team in (teams if status == 200 else []):
            st, channels = smoke.http(base, carol, "GET", f"/api/v4/users/me/teams/{team['id']}/channels")
            for c in (channels if st == 200 else []):
                if c.get("type") == "O" and (channel is None or c.get("name") == "town-square"):
                    channel = c
        if channel is None:
            check("start: carol has a channel for the chat links", False, teams)
            return
        now = int(time.time() * 1000)
        for message in ("[MSI GeForce RTX 5070 Ventus 2X](https://www.dns-shop.ru/product/msi-geforce-rtx-5070-ventus-2x/)",
                        "[relay-ios #412: agent dock](https://github.com/wowlocal/relay-ios/pull/412)",
                        "[«Минск FM — в дорогу», плейлист](https://music.apple.com/by/playlist/minsk-fm)"):
            st, post = smoke.http(base, carol, "POST", "/api/v4/posts", {"channel_id": channel["id"], "message": message})
            if st == 201:
                seeded.append((carol, post["id"]))
            # A second apart: the links sort by their (whole-second) send time.
            time.sleep(1.2)
        check("start: carol posted three links in «%s»" % channel.get("display_name"), len(seeded) == 3, len(seeded))

    def sections(s, key="startPageSections"):
        value = s.get(key) or []
        if isinstance(value, dict):
            value = value.get("sections") or []
        return {x.get("name"): x.get("rows") or [] for x in value}, [x.get("name") for x in value]
    state("frames", on="1")
    # The start page's language is the person's last conversation's: these scenarios are Russian ones.
    state("language", remember="ru")

    if "dns" in only:
        print("dns")
        out = open_page(BASE + "/dns.html", "dns", "DNS · корзина")
        check("dns: the shop opened", out.get("ok"), out)
        state("watch", task=key("dns"))
        time.sleep(1.5)
        idx = index_of(out.get("observation"), "В корзину")
        check("dns: «В корзину» is listed", idx is not None, out.get("observation", "")[:300])
        if idx is not None:
            job = smoke.background(lambda: cmd("click", {"index": idx}, task="dns"))
            time.sleep(1.0)
            s = state()
            shot("dns-3-click")
            bar = json.dumps(s, ensure_ascii=False)
            check("dns: the dock says «Нажимаю «В корзину»»", "Нажимаю «В корзину»" in bar, bar[:300])
            check("dns: the bar is docked under the page", "(docked)" in bar, bar[:300])
            job.join(30)
        shot("dns-after")

    if "confirm" in only:
        # Phase 2 (2.4): the bot asks to allow one consequential step; the summary in the dock, the button ringed.
        print("confirm")
        out = open_page(BASE + "/dns.html", "dns", "DNS · корзина")
        state("watch", task=key("dns"))
        time.sleep(1.2)
        idx = index_of(cmd("snapshot", {"full": True}, task="dns").get("observation"), "Перейти к оформлению")
        confirm = {"title": "Перейти к оформлению?", "kind": "checkout",
                   "rows": [{"label": "Сайт", "value": "dns-shop.ru"}, {"label": "Товары", "value": "RTX 5070, БП 750 Вт"}, {"label": "Итого", "value": "89 998 ₽"}],
                   "effect": "Виталик нажмёт «Перейти к оформлению» и остановится перед оплатой. Платить он не будет."}
        out = cmd("hand_over", {"reason": "confirm", "message": confirm["title"] + " " + confirm["effect"], "index": idx, "confirm": confirm}, task="dns")
        check("confirm: asked", out.get("ok"), out)
        time.sleep(1.5)
        s = state()
        shot("dns-6-confirm")
        bar = json.dumps(s, ensure_ascii=False)
        check("confirm: the dock shows the summary with Allow Once / Decline", "confirm: Перейти к оформлению?" in bar and "[Allow Once]" in bar, bar[:300])
        state("done")
        time.sleep(0.8)
        check("confirm: allowed, the agent drives again", "[Take over]" in json.dumps(state(), ensure_ascii=False))

    if "mfa" in only:
        print("mfa")
        out = open_page(BASE + "/mfa.html", "mfa", "Запись МИД · Минск")
        check("mfa: the form opened", out.get("ok"), out)
        state("watch", task=key("mfa"))
        time.sleep(1.5)
        field = index_of(out.get("observation"), "Enter the code")
        check("mfa: the code field is listed", field is not None, out.get("observation", "")[:300])
        if field is not None:
            job = smoke.background(lambda: cmd("hover", {"index": field}, task="mfa"))
            time.sleep(0.6)
            shot("mfa-2-label")
            job.join(20)
            msg = "Введи код с картинки и нажми Confirm. Я продолжу и проверю слоты на 21 декабря — записывать не буду."
            out = cmd("hand_over", {"message": msg, "index": field}, task="mfa")
            check("mfa: handed over", out.get("ok"), out)
            time.sleep(1.5)
            s = state()
            shot("mfa-4-your-turn")
            bar = json.dumps(s, ensure_ascii=False)
            check("mfa: the dock says «Ваш ход» with «Готово»", "Ваш ход" in bar and "[Done]" in bar, bar[:300])
            check("mfa: no request card over the page", not s.get("requestCard"), s.get("requestCard"))
            # The person types the code (the page's own field) and taps Done.
            state("js", which="agent", code="document.getElementById('code').value='355469'; return true")
            state("done")
            time.sleep(1.0)
            out = cmd("click", {"index": index_of(cmd("snapshot", task="mfa").get("observation"), "Confirm")}, task="mfa")
            check("mfa: the agent confirmed", out.get("ok"), out)
            time.sleep(0.8)
            shot("mfa-6-calendar")
            # A tap on the page while the agent is live pauses it.
            s = state()
            page = s.get("agentWebViewFrame") or s.get("webViewFrame")
            if isinstance(page, list) and len(page) == 4:
                tap(page[0] + page[2] / 2, page[1] + page[3] / 3)
            else:
                tap(200, 400)
            time.sleep(1.2)
            s = state()
            shot("mfa-5-paused")
            bar = json.dumps(s, ensure_ascii=False)
            check("mfa: a tap paused the agent («Страница у вас»)", "Страница у вас" in bar, bar[:300])
            out = cmd("snapshot", task="mfa", timeout=30)
            check("mfa: a command while paused is refused or held", out.get("error") in ("person_in_control", None), out)
            state("giveback")

    if "done" in only:
        # Phase 2 (2.2): the chat's progress post drives the dock, and once the turn ended the done panel shows the
        # summary and the bot's answer. Posted as the bot in the DM (the real MattermostSync path), deleted after.
        print("done")
        out = open_page(BASE + "/mfa.html", "mfa", "Запись МИД · Минск")
        state("watch", task=key("mfa"))
        time.sleep(1.0)
        now = int(time.time() * 1000)
        steps = [{"icon": "🌐", "text": "Открываю zapis.mfa.gov.by", "t": 0}, {"icon": "✋", "text": "Прошу ввести код", "t": 20},
                 {"icon": "👆", "text": "Нажимаю «Confirm»", "t": 140}, {"icon": "📅", "text": "Смотрю слоты на 21 декабря", "t": 200}]
        props = {"v": 1, "id": "v2shots", "state": "running", "lang": "ru", "started": now - 240000, "updated": now,
                 "current": {"icon": "📅", "text": "Смотрю слоты на 21 декабря"}, "steps": steps}
        posted = []
        status, post = smoke.http(base, token, "POST", "/api/v4/posts", {"channel_id": a.channel, "message": "📅 Смотрю слоты на 21 декабря…", "props": {"relay_progress": props}})
        check("done: the progress post was sent", status == 201, post)
        if status == 201:
            posted.append(post["id"])
            time.sleep(2.0)
            check("done: the dock shows the chat's step", "Смотрю слоты на 21 декабря" in json.dumps(state(), ensure_ascii=False))
            props.update({"state": "done", "finished": now + 1000, "summary": "✓ 9 шагов · 4 мин", "current": None})
            post["message"] = "✓ 9 шагов · 4 мин"
            post["props"] = {"relay_progress": props}
            smoke.http(base, token, "PUT", f"/api/v4/posts/{post['id']}", post)
            time.sleep(0.5)
            status, answer = smoke.http(base, token, "POST", "/api/v4/posts", {"channel_id": a.channel, "message": "На 21.12 слотов нет. Ближайший — 15.12 в 15:00. Ничего не бронировал; проверю снова через 30 минут."})
            if status == 201:
                posted.append(answer["id"])
            time.sleep(2.5)
            s = state()
            shot("mfa-7-done")
            bar = json.dumps(s, ensure_ascii=False)
            check("done: the done panel shows the summary and the answer", "✓ 9 шагов · 4 мин" in bar and "15.12 в 15:00" in bar and "[To chat]" in bar, bar[:400])
        for post_id in posted:
            smoke.http(base, token, "DELETE", f"/api/v4/posts/{post_id}")

    if "bar" in only:
        # Phase 2 (2.1): the bottom bar collapses to the host capsule as the agent scrolls, the dock stays above it;
        # scrolling up restores it; ⋯ opens the menu.
        print("bar")
        out = open_page(BASE + "/long.html", "long", "Новости · лента")
        state("watch", task=key("long"))
        time.sleep(1.2)
        cmd("scroll", {"direction": "down", "amount": 3}, task="long")
        time.sleep(1.2)
        s = state()
        shot("long-agent-collapsed")
        check("bar: scrolling down collapses the bar", s.get("topChromeCollapse") in (1, 1.0), s.get("topChromeCollapse"))
        cmd("scroll", {"direction": "up", "amount": 1}, task="long")
        time.sleep(1.2)
        s = state()
        check("bar: scrolling up restores it", s.get("topChromeCollapse") in (0, 0.0), s.get("topChromeCollapse"))
        tap(364, 825)
        time.sleep(1.2)
        shot("menu")
        tap(60, 300)
        time.sleep(0.8)
        state("giveback")

    favorites = (("https://www.dns-shop.ru/", "DNS"), ("https://plati.market/", "Plati"), ("https://zapis.mfa.gov.by/", "МИД"),
                 ("https://profi.ru/", "Profi"), ("https://www.dhl.com/", "DHL"), ("https://music.apple.com/", "Music"), ("https://github.com/", "GitHub"))

    def reset_favorites():
        state("favorite-clear")
        for url, title in favorites:
            state("favorite-add", url=url, title=title)

    if "start" in only or "start-typing" in only:
        # The hub's data: the lab's favourites, links in carol's chats, a task that needs the person (orange, first)
        # and one that waits, so the default bot («Попросить …») is the tasks' bot.
        reset_favorites()
        seed_chat_links()
        # Tasks of their own (the earlier scenarios' pages have moved on). After a full run the phone's page pool is
        # full (busy): the bot closes its earlier pages first.
        cmd("close", {"all": True})
        time.sleep(1.0)
        out = open_page(BASE + "/mfa.html", "mfa-hub", "Запись МИД · Минск")
        field = index_of(out.get("observation"), "Enter the code")
        if field is not None:
            cmd("hand_over", {"message": "введите код с картинки", "index": field}, task="mfa-hub")
        open_page(BASE + "/dns.html", "dns-hub", "DNS · корзина")
        state("unwatch")
        time.sleep(2.0)

    if "start" in only:
        print("start")
        reset_favorites()
        # The watched agent page goes back offscreen (its task stays live: «Сейчас идёт»), then the Apps tab's tile.
        state("unwatch")
        time.sleep(1.0)
        if state("browser-tile").get("error"):
            # The base build: the tile's blank page, and its address field focused as the tile does it today.
            state("browse", url="about:blank")
            time.sleep(1.5)
            tap(201, 100)
        time.sleep(2.5)
        s = state()
        shot("start")
        check("start: the start page shows", s.get("topShowsStartPage") is True, s.get("startPage"))
        check("start: it lists the live tasks and favourites", "live:" in str(s.get("startPage")) and "favorites:" in str(s.get("startPage")), s.get("startPage"))
        rows, names = sections(s)
        if seeded:
            for _ in range(10):
                if any("MSI GeForce RTX 5070" in r for r in rows.get("chatLinks", [])):
                    break
                time.sleep(1.0)
                rows, names = sections(state())
        expected = [n for n in ("live", "favorites", "chatLinks", "ask", "apps") if n in names]
        check("start: the hub's sections in the lab's order (live, favourites, chat links, ask, apps)", names == expected and names[:4] == ["live", "favorites", "chatLinks", "ask"], names)
        live = rows.get("live", [])
        check("start: «Сейчас идёт» puts the needs-you card first", bool(live) and live[0].endswith("[needsYou]"), live)
        chats = rows.get("chatLinks", [])
        check("start: «Из ваших чатов» lists the links carol posted, newest first, with who, which chat and when",
              len(chats) >= 3 and "Минск FM" in chats[0] and "MSI GeForce RTX 5070 Ventus 2X — dns-shop.ru" in " ".join(chats), chats)
        ask = rows.get("ask", [])
        check("start: «Попросить …» names the tasks' bot and offers the shop's chip", bool(ask) and ask[0].startswith("Попросить ") and any("Собрать корзину · DNS" in r for r in ask), ask)
        before = appearance()
        appearance("dark")
        time.sleep(1.5)
        shot("start-relay-dark")
        appearance("light")
        time.sleep(1.5)
        shot("start-relay-light")
        appearance(before)
        time.sleep(1.0)
        # «Изменить»: a real tap, then a move and a removal (as the drag and ⊖ do), «Готово» saves.
        axe("tap", "--id", "relay-start-favorites-edit")
        time.sleep(0.8)
        check("start: «Изменить» starts editing", state().get("startEditing") is True)
        state("start-edit-move", **{"from": "0", "to": "1"})
        state("start-edit-remove", host="github.com")
        time.sleep(0.6)
        shot("start-relay-edit")
        axe("tap", "--id", "relay-start-favorites-edit")
        time.sleep(1.0)
        s = state()
        hosts = [u.split("/")[2].replace("www.", "") for u in s.get("favorites") or []]
        check("start: «Готово» saves the new order without the removed site", not s.get("startEditing") and hosts[:2] == ["plati.market", "dns-shop.ru"] and "github.com" not in hosts, hosts)
        reset_favorites()
        time.sleep(1.0)
        # «Все» under the chat links: the list, then closed. (The remote, not a tap: the agent's chip floats over the
        # section's header at this height.)
        state("start-chats-all", on="1")
        time.sleep(1.5)
        check("start: «Все» opens the list of chat links", state().get("startChatsListShown") is True)
        shot("start-relay-chats-all")
        state("start-chats-all", on="0")
        time.sleep(1.0)
        # A chip: the bot's chat with the request typed in, not sent. (The remote: the chips lie under the bar until the
        # page is scrolled, and a tap there would land on the address field.)
        state("start-ask", n="0")
        time.sleep(2.5)
        s = state()
        check("start: a chip opens the bot's chat", "Chat" in str(s.get("top")), s.get("top"))
        shot("start-relay-ask")
        state("pop")
        time.sleep(1.0)
        state("pop")
        time.sleep(0.5)

    if "start-typing" in only:
        print("start-typing")
        state("browser-tile")
        time.sleep(2.5)
        # The bottom bar's address field (iPhone 17 Pro: the bar's row sits on the home indicator's inset).
        axe("tap", "-x", "201", "-y", "812")
        time.sleep(1.2)
        axe("type", "dns")
        time.sleep(2.0)
        s = state()
        typing = s.get("startTyping") or {}
        rows, names = sections(typing, "sections")
        shot("start-relay-typing")
        check("start-typing: the suggestions follow the typed text", typing.get("query") == "dns", typing)
        check("start-typing: «Сайты», «Попросить … · site», «Из ваших чатов», «Поиск» in that order", names == ["sites", "ask", "chatLinks", "search"], names)
        check("start-typing: the favourite comes first", (rows.get("sites") or [""])[0].startswith("dns-shop.ru · Избранное"), rows.get("sites"))
        check("start-typing: the shop's requests for the top site", rows.get("ask", [])[1:] == ["Собрать корзину", "Найти дешевле", "Проверить статус заказа"], rows.get("ask"))
        check("start-typing: the matching chat link", any("MSI GeForce RTX 5070" in r for r in rows.get("chatLinks", [])), rows.get("chatLinks"))
        check("start-typing: the web search", rows.get("search") == ["dns"], rows.get("search"))
        state("pop")
        time.sleep(0.5)

    for carol, post_id in seeded:
        smoke.http(base, carol, "DELETE", f"/api/v4/posts/{post_id}")

    if "tabs" in only:
        print("tabs")
        state("island", on="1")
        state("stop-all")
        state("tabs", on="0")
        time.sleep(1.0)
        # The person's own page, minimized («Ваши»).
        state("browse", url=BASE3 + "/github.html")
        time.sleep(2.5)
        state("minimize")
        time.sleep(1.5)
        background_tabs()
        out = open_page(BASE + "/dns.html", "dns", "DNS · корзина")
        check("tabs: the DNS page opened", out.get("ok"), out)
        out = open_page(BASE + "/mfa.html", "mfa", "Запись МИД · Минск")
        check("tabs: the МИД page opened", out.get("ok"), out)
        field = index_of(out.get("observation"), "Enter the code")
        out = cmd("hand_over", {"message": "Введи код с картинки и нажми Confirm.", "index": field}, task="mfa")
        check("tabs: the МИД page handed over", out.get("ok"), out)
        state("watch", task=key("mfa"))
        time.sleep(2.0)
        # ⧉ on the МИД page.
        state("tabs", on="1")
        time.sleep(4.0)
        s = state()
        shot("rec-tabs")
        overview = s.get("overview") or {}
        groups = overview.get("groups") or {}
        check("tabs: the overview is shown", overview.get("shown") is True, overview)
        check("tabs: three groups in order", overview.get("order") == ["agent", "background", "yours"], overview.get("order"))
        agent = groups.get("agent") or []
        check("tabs: «Задачи агента»: МИД first, «Нужны вы», current", len(agent) == 2 and "Нужны вы" in agent[0] and "(current)" in agent[0], agent)
        check("tabs: DNS waits («· ждёт»)", len(agent) == 2 and "ждёт" in agent[1], agent)
        bg = groups.get("background") or []
        check("tabs: «Фоновые»: Roveband and «DHL · N мин»", len(bg) == 2 and any("DHL · " in x and "мин" in x for x in bg), bg)
        check("tabs: «Ваши»: the minimized github page", any("127.0.0.1" in x for x in groups.get("yours") or []), groups.get("yours"))
        check("tabs: footer «<bot> · 2 · фон · 2»", str(overview.get("footer", "")).endswith(" · 2 · фон · 2"), overview.get("footer"))
        check("tabs: the agents' pages have pictures", all("(picture)" in x for x in agent), agent)
        isl = s.get("island") or {}
        check("tabs: the МИД request's island is expanded over the overview", isl.get("mode") == "expanded" and "Запись МИД" in str(isl.get("text")), isl)
        # ✕ on the first background card.
        state("tabs-tap", group="background", index="0", close="1")
        time.sleep(1.5)
        groups = (state().get("overview") or {}).get("groups") or {}
        check("tabs: ✕ stopped a background tab", len(groups.get("background") or []) == 1, groups.get("background"))
        # A tap on the DNS card watches its page.
        state("tabs-tap", group="agent", index="1")
        time.sleep(2.5)
        s = state()
        check("tabs: the overview closed", not (s.get("overview") or {}).get("shown"), s.get("overview"))
        watched = [t for t in (s.get("tasks") or []) if t.get("watched")]
        check("tabs: the DNS page is watched", any(str(t.get("key", "")).endswith("/dns") for t in watched), [t.get("key") for t in watched])
        shot("tabs-after-open")
        state("unwatch")
        time.sleep(1.0)

    if "island" in only:
        print("island")
        state("island", on="1")
        state("tabs", on="0")
        state("stop-all")
        time.sleep(1.0)
        background_tabs()
        out = open_page(BASE + "/dns.html", "dns", "DNS · корзина")
        check("island: the DNS page opened", out.get("ok"), out)
        state("unwatch")
        time.sleep(1.5)
        # The chat underneath: rec-dns-4 shows the island over the bot's DM.
        idx = index_of(out.get("observation"), "В корзину")
        job = smoke.background(lambda: cmd("click", {"index": idx}, task="dns")) if idx is not None else None
        time.sleep(1.0)
        isl = island()
        shot("rec-dns-4")
        check("island: compact while DNS works (spinner, step icon, ▶2)", isl.get("mode") == "compact" and "(spin)" in str(isl.get("text")) and "▶2" in str(isl.get("text")), isl)
        if isl.get("dynamicIsland"):
            frame = isl.get("frame") or [0, 0, 0, 0]
            check("island: compact just under the Dynamic Island, centred", frame[1] >= 48 and abs(frame[0] + frame[2] / 2 - 201) <= 1, frame)
        if job:
            job.join(30)
        s = state()
        check("island: the chip is gone", not s.get("chipVisible"), s.get("presence"))
        out = open_page(BASE + "/mfa.html", "mfa", "Запись МИД · Минск")
        state("unwatch")
        time.sleep(1.0)
        field = index_of(out.get("observation"), "Enter the code")
        out = cmd("hand_over", {"message": "Введи код с картинки и нажми Confirm. Я продолжу и проверю слоты на 21 декабря — записывать не буду.", "index": field}, task="mfa")
        check("island: the МИД page handed over", out.get("ok"), out)
        time.sleep(1.5)
        isl = island()
        shot("rec-mfa-3")
        check("island: expanded «Нужны вы · Запись МИД · Минск» with «Открыть»", isl.get("mode") == "expanded" and "Нужны вы · Запись МИД · Минск" in str(isl.get("text")) and "[Открыть]" in str(isl.get("text")), isl)
        frame = isl.get("frame") or [0, 0, 0, 0]
        if isl.get("dynamicIsland"):
            check("island: expanded just under the Dynamic Island", frame[1] >= 48, frame)
        check("island: clear of the navigation bar's back button (x ≥ 64)", len(frame) == 4 and frame[0] >= 64 and frame[0] + frame[2] <= 402 - 64, frame)
        bg = remote("bgtabs", **{"do": "state"})
        check("island: the background capsule stays away", (bg.get("host") or {}).get("indicator") is False, bg.get("host"))
        state("island-tap")
        time.sleep(2.5)
        s = state()
        watched = [t for t in (s.get("tasks") or []) if t.get("watched")]
        check("island: its tap opened the МИД page", any(str(t.get("key", "")).endswith("/mfa") for t in watched), [t.get("key") for t in watched])
        check("island: compact again for the rest (DNS, ▶2)", (s.get("island") or {}).get("mode") == "compact", s.get("island"))
        state("request-cant")
        state("unwatch")
        time.sleep(1.0)
        # Only background tabs: «🌐 ▶2».
        state("stop-all")
        time.sleep(1.5)
        isl = island()
        shot("st-bg-island")
        check("island: background tabs only («▶2»)", isl.get("mode") == "compact" and "▶2" in str(isl.get("text")), isl)
        # The off switch brings the chip and the capsule back.
        state("island", on="0")
        time.sleep(1.0)
        bg = remote("bgtabs", **{"do": "state"})
        check("island: off brings the capsule back", (bg.get("host") or {}).get("indicator") is True, bg.get("host"))
        state("island", on="1")
        remote("bgtabs", **{"do": "stop-all"})

    # The Live Activity scenarios' helpers (SpringBoard: the Dynamic Island, the lock screen).
    RELAY = "org.relaychat.Relay"
    DI = (201, 30)

    def act():
        return state().get("activity") or {}

    def front_relay():
        subprocess.run(["xcrun", "simctl", "launch", a.udid, RELAY], capture_output=True)
        time.sleep(2.5)

    def home():
        """Relay to the background (SpringBoard's home screen): the Dynamic Island shows the activity."""
        # A second press: the first is sometimes lost right after a debug-remote round trip (Relay stayed in front);
        # on the home screen it changes nothing.
        axe("button", "home")
        time.sleep(1.5)
        axe("button", "home")
        # SpringBoard draws the compact presentation a moment after the app's last update.
        time.sleep(5.0)

    def lock_screen():
        """Locks, then wakes to the lock screen (no passcode on the simulator)."""
        axe("button", "lock")
        time.sleep(2.0)
        axe("button", "lock")
        time.sleep(2.5)
        # iOS asks once in a while under the activity («Do you want to continue to allow Live Activities from
        # Relay?»): keep allowing (nothing happens without the prompt).
        if axe("tap", "--label", "Always Allow", "--element-type", "Button").returncode == 0:
            time.sleep(1.5)

    def unlock():
        axe("button", "home")
        time.sleep(1.5)
        axe("swipe", "--start-x", "201", "--start-y", "860", "--end-x", "201", "--end-y", "300", "--duration", "0.3")
        time.sleep(1.5)

    def sys_shot(name, crop=None):
        """AXe's screenshot: `simctl io screenshot` leaves SpringBoard's Dynamic Island out. `crop` (a fraction of
        the height from the top) also writes `<name>-top.png`."""
        path = os.path.join(a.out, f"{a.label}-{name}.png")
        axe("screenshot", "--output", path)
        print("  screenshot:", path)
        if crop:
            try:
                from PIL import Image
                im = Image.open(path)
                im.crop((0, 0, im.size[0], int(im.size[1] * crop))).save(path.replace(".png", "-top.png"))
            except Exception as e:
                print("  crop:", e)

    def island_shots(name):
        sys_shot(f"activity-island-{name}", crop=0.12)
        axe("touch", "-x", str(DI[0]), "-y", str(DI[1]), "--down", "--up", "--delay", "1.2")
        time.sleep(1.5)
        sys_shot(f"activity-island-{name}-expanded", crop=0.3)
        # Away from the expanded island (a tap on the wallpaper closes it).
        axe("tap", "-x", "201", "-y", "700")
        time.sleep(1.0)

    def log_since(entries, mark):
        return [e for e in (entries or []) if e not in mark]

    if "activity" in only:
        # Phase A of the Live Activity: local updates only. The debug remote answers only while Relay is in front, so
        # the background states are read back from the controller's log once Relay is open again.
        print("activity")
        state("activity-fake", off="1")
        state("activity-end")
        state("activity-details", on="0")
        state("activity-enabled", on="1")
        state("stop-all")
        time.sleep(1.0)
        before = act()
        check("activity: Live Activities are on for Relay", before.get("systemEnabled") is True, before)
        # 1. A task starts while Relay is open: the activity starts (the chat on screen, the page offscreen).
        out = open_page(BASE + "/dns.html", "la", "DNS · корзина")
        check("activity: the task's page opened", out.get("ok"), out)
        state("unwatch")
        time.sleep(2.5)
        s = act()
        check("activity: started with the task, working", s.get("live") is True and s.get("state") == "working" and s.get("id"), {k: s.get(k) for k in ("live", "state", "id", "requestError", "log")})
        check("activity: the content is under 4 KB", 0 < int(s.get("bytes") or 0) < 3500, s.get("bytes"))
        check("activity: the lock screen line is generic (no title or site)", "DNS" not in str(s.get("lock")) and "работает" in str(s.get("lock")), s.get("lock"))
        check("activity: the island line has the details", "DNS · корзина" in str(s.get("island")), s.get("island"))
        content = s.get("content") or {}
        check("activity: the link's account and task", content.get("a") and str(content.get("t", "")).endswith("/la"), content)
        # 2. Relay to the background: paused (iOS suspends the page; the cloud browser is off here).
        mark = list(s.get("log") or [])
        home()
        island_shots("paused")
        lock_screen()
        sys_shot("activity-lock-paused")
        unlock()
        front_relay()
        s = act()
        new = log_since(s.get("log"), mark)
        check("activity: paused (or in the cloud) written at the hide", any("update: paused:" in e or "update: cloud:" in e for e in new), new)
        check("activity: no «paused» notification while the activity is live", not any("relay-agent-paused" in n and "replaced" not in n for n in (state().get("notifications") or [])[-3:]), state().get("notifications"))
        check("activity: working again in front", s.get("state") == "working", s.get("state"))
        # 3. A hand-over: needs you (orange), its alert replaces the local notification.
        idx = index_of(cmd("snapshot", task="la").get("observation"), "В корзину")
        out = cmd("hand_over", {"message": "Введи код с картинки и нажми Confirm.", "index": idx if idx is not None else 1}, task="la")
        check("activity: handed over", out.get("ok"), out)
        time.sleep(2.0)
        s = act()
        check("activity: needs you at once", s.get("state") == "needs", {k: s.get(k) for k in ("state", "lock", "island")})
        check("activity: the lock screen says «… нужны вы», not the request", "нужны вы" in str(s.get("lock")) and "Введи код" not in str(s.get("lock")), s.get("lock"))
        mark = list(s.get("log") or [])
        home()
        island_shots("needs-you")
        lock_screen()
        sys_shot("activity-lock-needs-you")
        # The setting: the lock screen shows the request too.
        unlock()
        front_relay()
        posted = state().get("notifications") or []
        check("activity: the needs-you notification was replaced by the activity", any(n.startswith("relay-agent-") and "replaced by the live activity" in n for n in posted), posted[-4:])
        state("activity-details", on="1")
        time.sleep(1.0)
        s = act()
        check("activity: details on: the lock screen has the request", "Введи код" in str(s.get("lock")), s.get("lock"))
        lock_screen()
        sys_shot("activity-lock-needs-you-details")
        unlock()
        front_relay()
        state("activity-details", on="0")
        # The activity's tap: relay://agent?account=…&task=… opens the task's page (through the app's URL opener).
        link = f"relay://agent?account={content.get('a')}&task={content.get('t')}"
        subprocess.run(["xcrun", "simctl", "openurl", a.udid, link], capture_output=True)
        time.sleep(1.5)
        # `simctl openurl` asks «Open in "Relay"?» first (the activity's own tap does not).
        axe("tap", "--label", "Open", "--element-type", "Button")
        time.sleep(3.0)
        s = state()
        watched = [t for t in (s.get("tasks") or []) if t.get("watched")]
        check("activity: its link opened the task's page", any(str(t.get("key", "")).endswith("/la") for t in watched), {"watched": [t.get("key") for t in watched], "log": ((s.get("activity") or {}).get("log") or [])[-3:]})
        state("unwatch")
        time.sleep(1.0)
        # 4. Done: the person's Done, then the chat's finished progress post and the answer (as the bot), with Relay
        # on another tab (the chat not on screen: the done activity stays on the lock screen for 15 minutes).
        state("request-done")
        time.sleep(1.0)
        remote("apps", **{"do": "tab"})
        time.sleep(1.0)
        now = int(time.time() * 1000)
        steps = [{"icon": "🌐", "text": "Открываю dns-shop.ru", "t": 0}, {"icon": "👆", "text": "Нажимаю «В корзину»", "t": 30},
                 {"icon": "✋", "text": "Прошу ввести код", "t": 60}]
        props = {"v": 1, "id": "la-shots", "state": "done", "lang": "ru", "started": now - 240000, "updated": now, "finished": now,
                 "summary": "✓ 9 шагов · 4 мин", "steps": steps}
        posted_ids = []
        status, post = smoke.http(base, token, "POST", "/api/v4/posts", {"channel_id": a.channel, "message": "✓ 9 шагов · 4 мин", "props": {"relay_progress": props}})
        check("activity: the done progress post was sent", status == 201, post)
        if status == 201:
            posted_ids.append(post["id"])
        time.sleep(1.0)
        status, post = smoke.http(base, token, "POST", "/api/v4/posts", {"channel_id": a.channel, "message": "Добавил RTX 5070 в корзину. Оформлять не стал — жду вашего решения."})
        if status == 201:
            posted_ids.append(post["id"])
        time.sleep(3.0)
        s = act()
        check("activity: done ends it with the summary, left for 15 minutes", any("end: done: ✓ 9 шагов · 4 мин" in e and "after 15 min" in e for e in (s.get("log") or [])), (s.get("log") or [])[-5:])
        lock_screen()
        sys_shot("activity-lock-done")
        unlock()
        front_relay()
        for pid in posted_ids:
            smoke.http(base, token, "DELETE", f"/api/v4/posts/{pid}")
        state("stop-all")
        time.sleep(1.0)
        # 5. The other states' looks (made-up contents through the controller): confirm, in the cloud, background only.
        for name, kw in (("confirm", {"state": "confirm", "title": "DNS · корзина", "site": "dns-shop.ru", "message": "Перейти к оформлению?", "steps": "6"}),
                         ("cloud", {"state": "cloud", "title": "Запись МИД · Минск", "site": "mid.by", "step": "📅 Смотрю слоты", "icon": "📅", "steps": "4"}),
                         ("background", {"state": "bg", "bg": "2", "playing": "1", "title": "Roveband"}),
                         ("working", {"state": "working", "title": "DNS · корзина", "site": "dns-shop.ru", "step": "👆 Нажимаю «В корзину»", "steps": "3", "more": "2"})):
            r = state("activity-fake", **kw)
            time.sleep(1.5)
            check(f"activity: made-up {name} shown", (r.get("activity") or {}).get("state") == kw["state"], (r.get("activity") or {}).get("island"))
            home()
            island_shots(name)
            front_relay()
        state("activity-fake", off="1")
        state("activity-end")
        time.sleep(1.0)
        s = act()
        check("activity: ended after the run", s.get("live") is False, {k: s.get(k) for k in ("live", "state", "system")})
        front_relay()

    if "activity-push" in only:
        # Phase B of the Live Activity: the browser plugin (0.17.0) pushes through sandbox APNs (its sender is the
        # calls plugin's) while Relay is not running at all, so whatever changes on the island and the lock screen
        # came by push. The debug remote answers only while Relay is in front: the push side is read back from the
        # plugin (`activity-server`) and the dev server's log once Relay is open again.
        print("activity-push")
        container = os.environ.get("RELAY_DEV_CONTAINER", "mmdev-mattermost-1")
        started_at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

        def relay_running():
            out = subprocess.run(["xcrun", "simctl", "spawn", a.udid, "launchctl", "list"], capture_output=True, text=True).stdout
            return any("UIKitApplication:" + RELAY in line for line in out.splitlines())

        def server_pushes():
            """The plugin's push lines in the dev server's log since the run started: (content, priority, status)."""
            out = subprocess.run(["docker", "logs", "--since", started_at, container], capture_output=True, text=True)
            lines = []
            for line in (out.stdout + out.stderr).splitlines():
                if "live activity push" not in line:
                    continue
                try:
                    entry = json.loads(line)
                except ValueError:
                    # The console format: key=value pairs (a value with spaces in quotes).
                    entry = {m.group(1): m.group(2).strip('"') for m in re.finditer(r'(\w+)=("[^"]*"|\S*)', line)}
                try:
                    lines.append((entry.get("content"), int(entry.get("priority") or 0), int(entry.get("status") or 0), entry.get("reason", "")))
                except ValueError:
                    continue
            return lines

        def progress_props(state_, current=None, steps=4, summary=None):
            now_ms = int(time.time() * 1000)
            props = {"v": 1, "id": "la-push", "state": state_, "lang": "ru", "started": run_started, "updated": now_ms,
                     "steps": [{"icon": "🌐", "text": "Открываю dns-shop.ru", "t": 0}] * steps}
            if current:
                props["current"] = {"icon": current[0], "text": current[1]}
            if summary:
                props["summary"] = summary
                props["finished"] = now_ms
            return props

        state("activity-fake", off="1")
        state("activity-end")
        state("activity-details", on="0")
        state("activity-enabled", on="1")
        state("stop-all")
        time.sleep(1.0)
        run_started = int(time.time() * 1000)
        # 1. A task starts with Relay in front: the activity starts with a push token, registered with the plugin.
        out = open_page(BASE + "/dns.html", "lp", "DNS · корзина")
        check("activity-push: the task's page opened", out.get("ok"), out)
        state("unwatch")
        push = {}
        for _ in range(20):
            time.sleep(1.0)
            push = act().get("push") or {}
            if push.get("registered") and push.get("supported") != "unknown":
                break
        s = act()
        check("activity-push: the activity started", s.get("live") is True and s.get("state") == "working", {k: s.get(k) for k in ("live", "state", "requestError")})
        check("activity-push: ActivityKit issued a push token on the simulator", bool(push.get("token")), push)
        check("activity-push: registered with the plugin, which can push", push.get("registered") is True and push.get("supported") == "yes", push)
        check("activity-push: the sandbox environment", push.get("environment") == "sandbox", push.get("environment"))
        state("activity-server")
        time.sleep(1.5)
        server = (act().get("push") or {}).get("server") or {}
        mine = list((server.get("activities") or {}).values()) if isinstance(server, dict) else []
        check("activity-push: the plugin has it, the app drives", len(mine) == 1 and mine[0].get("driver") == "app", server)
        # A progress post as the bot (the turn's chat line): the app and the plugin both follow it.
        status, post = smoke.http(base, token, "POST", "/api/v4/posts", {"channel_id": a.channel, "message": "", "props": {"relay_progress": progress_props("running", ("🌐", "Открываю dns-shop.ru"), 2)}})
        check("activity-push: the progress post was sent", status == 201, post)
        progress_id = post.get("id") if status == 201 else None
        time.sleep(2.0)
        # 2. Relay to the background (paused, the plugin drives), then killed: nothing on the phone can update the
        # activity any more.
        home()
        time.sleep(3.0)
        sys_shot("activity-push-0-paused", crop=0.12)
        subprocess.run(["xcrun", "simctl", "terminate", a.udid, RELAY], capture_output=True)
        time.sleep(2.0)
        check("activity-push: Relay is not running", not relay_running(), "still listed by launchd")
        # 3. A step (the chat's progress post edited): working, at priority 5. APNs takes it, but the simulator does not
        # show a priority-5 Live Activity push (measured: still not shown after 66 s, with expiration 0 or 1 h; the
        # same content at priority 10 shows within 8 s), so the island and the lock screen keep the paused content.
        if progress_id:
            smoke.http(base, token, "PUT", f"/api/v4/posts/{progress_id}/patch", {"props": {"relay_progress": progress_props("running", ("🔎", "Ищу RTX 5070 в каталоге"), 4)}})
        time.sleep(6.0)
        island_shots("push-1-step")
        lock_screen()
        sys_shot("activity-push-1-step-lock")
        unlock()
        # 4. A hand-over: the phone is gone (the person is offline), the plugin refuses it to the bot and pushes
        # needs you at priority 10 with the alert.
        out = cmd("hand_over", {"message": "Введи код с картинки и нажми Confirm.", "lang": "ru"}, task="lp", title="DNS · корзина", timeout=20)
        check("activity-push: the hand-over found no Relay online", out.get("error") in ("client_unavailable", "timeout", None), out)
        time.sleep(5.0)
        island_shots("push-2-needs-you")
        lock_screen()
        sys_shot("activity-push-2-needs-you-lock")
        unlock()
        # 5. Done: the progress post finished and the bot's answer: the activity ends, left on the lock screen.
        posted = [progress_id] if progress_id else []
        if progress_id:
            smoke.http(base, token, "PUT", f"/api/v4/posts/{progress_id}/patch", {"props": {"relay_progress": progress_props("done", None, 9, "✓ 9 шагов · 4 мин")}})
        status, answer = smoke.http(base, token, "POST", "/api/v4/posts", {"channel_id": a.channel, "message": "Добавил RTX 5070 в корзину. Оформлять не стал — жду вашего решения."})
        if status == 201:
            posted.append(answer["id"])
        time.sleep(8.0)
        lock_screen()
        sys_shot("activity-push-3-done-lock")
        unlock()
        sys_shot("activity-push-3-done-home", crop=0.12)
        check("activity-push: Relay stayed not running through the pushes", not relay_running(), "launched")
        pushes = server_pushes()
        print("  pushes:", pushes)
        kinds = [p[0] for p in pushes if p[2] == 200]
        check("activity-push: APNs took a step at priority 5", any(p[0] == "working" and p[1] == 5 and p[2] == 200 for p in pushes), pushes)
        check("activity-push: APNs took needs you at priority 10", any(p[0] == "needs" and p[1] == 10 and p[2] == 200 for p in pushes), pushes)
        check("activity-push: APNs took the end at priority 10", any(p[0] == "end" and p[1] == 10 and p[2] == 200 for p in pushes), pushes)
        check("activity-push: every push was accepted", pushes and all(p[2] == 200 for p in pushes), pushes)
        # 6. Relay again: the activity the server ended is gone from the system's list, the app drives again.
        front_relay()
        time.sleep(2.0)
        state("activity-server")
        time.sleep(1.5)
        s = act()
        push = s.get("push") or {}
        server = push.get("server") or {}
        print("  system:", s.get("system"), "log:", (s.get("log") or [])[-6:])
        mine = list((server.get("activities") or {}).values()) if isinstance(server, dict) else []
        check("activity-push: the plugin's push log", any("end 200" in str(e) for m in mine for e in (m.get("pushes") or [])) or not mine, mine)
        check("activity-push: no activity left running", not any(" active " in str(x) for x in (s.get("system") or [])), s.get("system"))
        for pid in posted:
            smoke.http(base, token, "DELETE", f"/api/v4/posts/{pid}")
        state("stop-all")
        state("activity-end")
        time.sleep(1.0)
        front_relay()

    with open(os.path.join(a.out, f"{a.label}-checks.json"), "w") as f:
        json.dump(checks, f, ensure_ascii=False, indent=1)
    failed = [c for c in checks if not c["ok"]]
    print(f"{len(checks) - len(failed)}/{len(checks)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
