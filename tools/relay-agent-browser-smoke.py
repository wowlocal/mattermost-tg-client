#!/usr/bin/env python3
"""Scripted agent for the Relay Agent Browser (docs/relay-agent-browser.md): drives a person's Relay browser through
the org.relaychat.browser plugin with a bot token, step by step, and prints each result.

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \
    tools/relay-agent-browser-smoke.py --user <person user id> --channel <DM channel id> [--page URL] [--out DIR]

Steps: open the test shop page, search for "mug" (type + Enter), add the first result to the cart, fill the e-mail
field, take an annotated screenshot, then close. The bot needs the person to tap Allow on the first step.

--eval runs the eval cases instead (the server must allow 127.0.0.1:8893 in EvalAllowedSites, and not localhost, or
every site with `*` and --all-sites; the bot must not be always allowed, or there are no sheets):
  1. allowed run (isolated world): document.title and console.log output; the person taps Run Once
  2. denied run: the person taps Don't Allow
  3. page-world run reading window.relayTestShop (the isolated world cannot see it); the person taps Allow on
     This Site, after which a further run on the same origin needs no answer (3b)
  4. refused run: the same server reached as localhost:8893, not allowlisted; no prompt, error site_not_allowed
     (with --all-sites: localhost:8893 is allowed too, so it asks: the person taps Run Once)
Then it prints the notes the plugin posted in the channel. Answer the sheets on the device in that order (the
simulator's debug remote: agent-browser do=eval-once, do=eval-deny, do=eval-site).

--extras (needs --udid: it drives the debug remote, tools/relay-remote.py) checks taps, hover, rich text editors,
sideways scrolling and Take over / Give back on the test shop:
  1. types into the Quill editor, the plain contenteditable and the strict editor (which ignores synthetic input,
     so the text goes in with execCommand) and reads the text each shows on the page
  2. hovers the Categories menu (opens on mouseenter / pointerenter only) and clicks Teapots in it
  3. brings the Featured carousel on screen, scrolls it right until Card 6 shows, then left with an index
  4. Take over while a `wait` runs (the result says so), then a command queued while the person has the page waits
     until Give back and returns with the note and a fresh page; with --axe it also taps the page during the
     running command and checks the cover's hint
  5. a command whose timeout passes while the person has the page answers person_in_control
--permissions (needs --udid) checks Always Allow: allow-always, close + open without a prompt, an app relaunch +
open without a prompt, an always-allowed bot's eval runs without a sheet (approval trusted) on two origins (the second,
localhost:8893, needs EvalAllowedSites `*`), Stop then a prompt again (Allow keeps the saved permission), Stop and
Forget then a prompt and an empty saved list. With --axe the Always Allow answer and Stop and Forget are real touches on the menus.
Screenshots go to --out.

--apps (needs --udid) checks bot apps (docs/relay-agent-browser.md, "Bot apps") without a model: a counter app pushed
through the plugin (POST /v1/apps, /versions), app_report while it is closed (cached, not open), app_open, the
browser tools on it without a prompt (click, snapshot, console, eval with approval "app", screenshot), a push while
it is open (reloaded within the wait, the count in localStorage kept), data (PUT /data/<key>, the page's relay:data
listener shows it), rollback (a new version with the old files), rename (same id, same storage), Reset Data (the
count back to 0), delete (gone from the list) and that a deleted id is never given out again.

--native-helpers (needs --udid and --axe: real touches) checks the bot apps' relay.fetch and relay.browse
(docs/relay-agent-browser.md, "Native helpers") against the session test site
(tools/relay-agent-browser-testpage/session-server.py on 127.0.0.1:8894, started if it is not running) and the real
internet, from an app pushed through the plugin ("Native Helpers", which renders every result):
  1. the Apps tab's Browser tile: AXe taps it, the empty page has the address field focused, github.com typed with
     the keyboard loads; the agent's snapshot works on that browser (the bot's permission answered if asked)
  2. signed out (relay.fetch of /logout clears the cookie), the app gets 401 from the cookie-protected, no-CORS JSON
     and plain fetch() fails; then a sign-in with AXe in Relay's browser (Browser tile, address, password, Sign in),
     and relay.fetch reads the JSON; the counter cookie the site sets comes back (write-back)
  3. relay.fetch details: JSON, form and multipart bodies, redirects (follow / manual / error), errors, abort
  4. relay.browse of a page built by JavaScript, in the page world (site globals) and the isolated world (none),
     with args, waitFor (selector and function), a thrown error, wait_timeout, and keep (the same tab twice)
  5. relay.browse of a page that needs a sign-in: interactive false fails with needs_person [login]; then Relay's
     browser shows it with the bar, AXe signs in and taps Done, the app gets the page's text; Stop answers cancelled
  6. the real internet: github.com/users/wowlocal/contributions parsed (compared with the Mac's own fetch) and
     api.github.com JSON
  7. large and binary: 8 MB of bytes (SHA-256 checked), a 3 MB JSON, a PNG shown in the app, a 2 MB browse value
Screenshots and index.json go to --shots (default --out).

--context (needs --udid and --axe; the bot is a live model: the relaybrowser profile's gateway) checks the browsing
context (docs/relay-agent-browser.md, "Browsing context") through real DM posts sent from Relay's composer (the
debug remote's send, the send button's path), reading the person's posts back (their own session: RELAY_PERSON_MM_TOKEN,
or a login with infra/dev-server/.env) and, with --state-db, the turns' api_content read-only:
  1. Clear Browsing History, then the Browser tile (AXe) on a review article, closed; "what is this?": the post carries
     props.relay_context (page, closed, the person), the turn's api_content has the note, the bot answers about it
  3. a second question with no new browsing: no relay_context, no note on the turn, the bot still answers from the page
  2. a page built by JavaScript, text selected, minimized: the post says minimized with the selection, the bot answers
     from the live page (page_text); then the bot's open reuses the minimized browser (no second one)
  4. a bot app opened and closed, "what was I just using?": the post names the app, the bot says its name
  5. a shared channel and a DM with a person: no relay_context
  6. Clear Browsing History from the browser's menu (AXe): nothing kept, page_text answers unknown_page, the next DM
     post carries nothing
Pages get a run-unique query (?run=<time>): the bot's session goes on, and a page it was told about is not told again.
Screenshots, index.json, transcripts.json and api-content-delta.json go to --shots.

--widgets (needs --udid; --axe for the interactive widget's real taps) checks the Apps tab's widgets
(docs/relay-agent-browser.md, "Widgets") without a model: relay.json refused and accepted (warnings), the tab's order,
app_report with each widget's readiness, overflow, background, errors and the contact sheet, data delivered as an event
or a reload, the interactive widget, the morph into the app and the agent's tools on it, Size / Remove / Show Widget,
snapshots and a killed web process, the snapshotOnly policy, a version without a widget, rollback and delete
(widgets_cases lists the steps), then widget-only apps (relay.json "page": false) and "opens": false (cases 11-17,
widget_only_cases; --widget-only runs them alone), then hidden app icons (cases 18-22, icon_hidden_cases;
--icon-hidden runs them alone). Screenshots go to --out (widget-only: --shots/widget-only with an
index.json).

--agent (needs --udid; --state-db for the tell turns; the bot's Hermes worker must run: the relaybrowser profile's
gateway) checks relay.agent (docs/relay-agent-browser.md, "relay.agent") from a pushed "Agent Bridge" app, no person:
  1. status() online; tools() lists MCP tools and read-only built-ins only; tools(name) has the schema
  2. call(mcp__github__get_me) and search_repositories user:wowlocal through the profile's GitHub MCP (the result
     names the registry scope: the relaybrowser profile's home), compared with GitHub's API on the Mac
  3. call(web_search) runs; terminal and client_browser_open are tool_not_allowed; an unknown tool is unknown_tool
  4. ask over relay.fetch data with a JSON schema (grounded: the names and the language are checked); ask … into
     (relay:data, relay.data); into that lands after the app was closed at once; the maxAge cache
  5. app_worker: false in the profile (the Mac "offline"): status offline, a call fails at once with
     agent_unavailable, a tell is still queued; then the config is restored
  6. three tells → one injected turn (coalesced) with a real reply, the turn's actor is the person (context.jsonl);
     a tell held in the outbox (debug remote agent-hold), Relay terminated, relaunched: replayed, delivered, a turn
  7. a presence wake: registered while Relay is closed, settled by the next launch
Screenshots and index.json go to --shots.
"""
import argparse, base64, json, os, signal, subprocess, sys, threading, time, urllib.error, urllib.request, uuid

PLUGIN = "/plugins/org.relaychat.browser"
# --v1: drive the plugin with contract v1 (one request held until the result) instead of v2.
USE_V1 = False


def http(base, token, method, path, body=None, timeout=30):
    """(status, JSON) of one request to Mattermost; status 0 when it failed."""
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
    except Exception as e:
        return 0, {"error": "request_failed", "detail": str(e)[:200]}


def command(base, token, user, channel, action, args=None, timeout=90, cid=None, task=None, title=None, root_id=None):
    """One command. v2: POST /v2/commands (waits ≤20 s), then GET ?wait=20 until it ends; every request is short.
    `task`, `title`, `root_id`: the parallel-tasks fields (docs/relay-agent-tasks.md, plugin 0.9.0)."""
    started = time.time()
    if USE_V1:
        status, out = http(base, token, "POST", PLUGIN + "/v1/commands", {"user_id": user, "channel_id": channel,
                           "action": action, "args": args or {}, "timeout_ms": timeout * 1000}, timeout + 15)
        if status != 200:
            out.setdefault("http", status)
        out["_seconds"] = round(time.time() - started, 2)
        return out
    cid = cid or str(uuid.uuid4())
    body = {"id": cid, "user_id": user, "channel_id": channel, "action": action, "args": args or {},
            "timeout_ms": timeout * 1000}
    if task:
        body["task"] = task
    if title:
        body["task_title"] = title
    if root_id:
        body["root_id"] = root_id
    status, view = http(base, token, "POST", PLUGIN + "/v2/commands?wait=20", body)
    requests = 1
    while status in (0, 202) or status >= 500:
        if time.time() - started > timeout + 30:
            break
        if status != 202:
            time.sleep(1.0)
            status, view = http(base, token, "POST", PLUGIN + "/v2/commands?wait=20", body)
        else:
            status, view = http(base, token, "GET", PLUGIN + f"/v2/commands/{cid}?wait=20")
        requests += 1
    if status == 200 and view.get("state") == "done":
        out = dict(view.get("result") or {})
    elif status == 200:
        out = {"ok": False, "error": view.get("error"), "detail": view.get("detail")}
    else:
        out = dict(view)
        out.setdefault("ok", False)
        out["http"] = status
    for key in ("warning", "client_contract_version", "client_features", "task_ignored"):
        if key in view:
            out["_" + key] = view[key]
    out.update({"_seconds": round(time.time() - started, 2), "_id": cid, "_state": view.get("state"), "_requests": requests})
    return out


def consent_answer(udid, what):
    """The permission question is Telegram's alert (docs/relay-consent-alert.md, BROW-050): its buttons are not in the
    accessibility tree, so this answers it through the debug remote (do=allow|allow-always|deny), as its buttons do.
    The real taps on the alert are tools/relay_qa/scenarios/browser/agent_consent_*.py."""
    remote(udid, what)


def remote(udid, what):
    """The debug remote's agent-browser command; returns its state."""
    out = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-remote.py"),
                          udid, "agent-browser", "do=" + what], capture_output=True, text=True)
    try:
        result = json.loads(out.stdout)
    except ValueError:
        return {"error": out.stderr.strip() or out.stdout.strip()}
    state = result.get("extra", {})
    if not result.get("ok"):
        state["error"] = result.get("error")
        print(f"  debug remote do={what}: {state['error']}")
    return state


def screenshot(udid, path):
    subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", path], capture_output=True)
    print("  screenshot:", path)


def background(fn):
    """Runs fn on a thread; join() returns its value."""
    box = {}
    thread = threading.Thread(target=lambda: box.setdefault("value", fn()), daemon=True)
    thread.start()

    class Handle:
        def alive(self):
            return thread.is_alive()

        def join(self, timeout=None):
            thread.join(timeout)
            return box.get("value")
    return Handle()


def visible_text(observation):
    for line in (observation or "").splitlines():
        if line.startswith("VISIBLE TEXT:"):
            return line
    return ""


def find(observation, needle):
    for line in (observation or "").splitlines():
        line = line.lstrip("*")
        if line.startswith("[") and needle.lower() in line.lower():
            return int(line[1:line.index("]")])
    return None


def main():
    if "--thread-follow" in sys.argv:
        # Thread follow (docs/relay-thread-follow.md): a scripted bot that answers in its thread, real sends from the
        # composer; its own options (tools/relay_thread_follow_smoke.py --help).
        args = [x for x in sys.argv[1:] if x != "--thread-follow"]
        sys.exit(subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay_thread_follow_smoke.py"), *args]).returncode)
    ap = argparse.ArgumentParser()
    ap.add_argument("--user", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--page", default="http://127.0.0.1:8893/index.html")
    ap.add_argument("--out", default=".")
    ap.add_argument("--keep-open", action="store_true")
    ap.add_argument("--eval", action="store_true", help="run the eval cases instead of the shop steps")
    ap.add_argument("--extras", action="store_true", help="taps, hover, rich editors, sideways scroll, Take over")
    ap.add_argument("--permissions", action="store_true", help="Always Allow, Stop, Stop and Forget")
    ap.add_argument("--udid", help="the simulator, for the debug remote (--extras, --permissions)")
    ap.add_argument("--axe", help="AXe binary: real touches on the simulator (cover hint, menus)")
    ap.add_argument("--all-sites", action="store_true", help="--eval: the server's EvalAllowedSites is *")
    ap.add_argument("--durability", action="store_true", help="contract v2: hand-over, cancel, reconnect, relaunch, watchdog")
    ap.add_argument("--shots", help="--durability: where the scenario screenshots go (default --out)")
    ap.add_argument("--v1", action="store_true", help="use contract v1 (one held request per command)")
    ap.add_argument("--apps", action="store_true", help="bot apps: push, reload report, browser tools on an app, data, rollback, rename, reset, delete")
    ap.add_argument("--native-helpers", action="store_true", help="bot apps' relay.fetch / relay.browse, the Browser tile (needs --axe)")
    ap.add_argument("--context", action="store_true", help="browsing context: real DM questions to the bot (a model) about pages browsed in Relay (needs --axe)")
    ap.add_argument("--state-db", help="--context: the bot's Hermes state.db, read-only (the turns' api_content)")
    ap.add_argument("--person", default="carol", help="--context: the person's username (their own posts are read with their session)")
    ap.add_argument("--widgets", action="store_true", help="the Apps tab's widgets: manifest, reports, data, taps, morph, sizes, snapshots, rollback, delete (no model)")
    ap.add_argument("--widget-only", action="store_true", help="--widgets cases 11-17 alone: widget-only apps (relay.json page: false) and opens: false (needs --axe)")
    ap.add_argument("--icon-hidden", action="store_true", help="--widgets cases 18-22 alone: hidden app icons (show_icon, the person's Hide Icon / Show Icon; needs --axe)")
    ap.add_argument("--layout", action="store_true", help="the Apps tab's layout (docs/relay-apps-layout.md): no widget labels, a widget tap expands in place (card), collapse by dim and swipe, full screen from the card, the bot's layout, the person's override, open_mode (needs --axe)")
    ap.add_argument("--tg-widgets", action="store_true", help="Telegram-format widgets in chat: corpus boot, render, live state, requests, refusals, report, kill switch, relaunch (no model; needs --axe)")
    ap.add_argument("--tg-bot-token-file", default=os.environ.get("RELAY_TGW_BOT_TOKEN_FILE"), help="--tg-widgets: a file with the token of the bot that posts and answers (not one a Hermes worker serves); default $RELAY_TGW_BOT_TOKEN_FILE")
    ap.add_argument("--person-session-file", default=os.environ.get("RELAY_PERSON_SESSION_FILE"), help="--tg-widgets: a file with the person's session token (a person's own post); default $RELAY_PERSON_SESSION_FILE")
    ap.add_argument("--agent", action="store_true", help="relay.agent from a bot app: tools, call (MCP, built-ins), ask, into, cache, offline, tell, outbox, presence wake")
    ap.add_argument("--profile-home", default="~/.hermes/profiles/relaybrowser", help="--agent: the bot's Hermes profile (its config is switched for the offline case, then restored)")
    ap.add_argument("--offscreen", action="store_true", help="the agent's page offscreen: cards, chip, watch, hand-over attention, keep-awake, background (needs --udid, --axe)")
    ap.add_argument("--other-chat", default="dm:dave", help="--offscreen: the chat carol uses meanwhile (debug remote `chat query=`; not the bot's DM, where a post starts a turn of its model)")
    ap.add_argument("--tasks", action="store_true", help="parallel agent tasks: two sites, interleaving, the stack and list, watch, Stop, hand-overs, Take over, the cap, keep-awake, the default task (needs --udid; --axe for the real taps)")
    ap.add_argument("--tasks-cases", help="only these of the review's task cases, e.g. 12,13,15,16,17,18,19,20 (needs --udid)")
    ap.add_argument("--tasks-basic-only", action="store_true", help="--tasks: cases 1-11 and 21 only")
    ap.add_argument("--second-token-file", default=os.environ.get("RELAY_BROWSER_MM_TOKEN2_FILE"), help="--tasks: a second bot's token file (cases 13, 20); never printed")
    ap.add_argument("--second-channel", default=os.environ.get("RELAY_BROWSER_CHANNEL2"), help="--tasks: the second bot's DM (or channel) with the person")
    ap.add_argument("--one", help="send one command (action) and print its result as JSON (with --args, --id)")
    ap.add_argument("--args", default="{}", help="--one: the args as JSON")
    ap.add_argument("--id", help="--one: the command id")
    ap.add_argument("--timeout", type=int, default=90, help="--one: the command's timeout in seconds")
    a = ap.parse_args()
    global USE_V1
    USE_V1 = a.v1
    if (a.extras or a.permissions or a.durability or a.apps or a.native_helpers or a.context or a.agent or a.widgets or a.widget_only or a.icon_hidden or a.tg_widgets or a.layout) and not a.udid:
        ap.error("--extras, --permissions, --durability, --apps, --native-helpers, --context and --agent need --udid")
    if (a.native_helpers or a.context) and not a.axe:
        ap.error("--native-helpers and --context need --axe (real touches)")
    base, token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
    if a.one:
        res = command(base, token, a.user, a.channel, a.one, json.loads(a.args), a.timeout, a.id)
        res.pop("image_base64", None)
        print(json.dumps(res))
        return
    log = []

    def step(action, args=None, timeout=90, cid=None):
        res = command(base, token, a.user, a.channel, action, args, timeout, cid)
        image = res.pop("image_base64", None)
        if image:
            path = os.path.join(a.out, f"step{len(log) + 1}-{action}.jpg")
            open(path, "wb").write(base64.b64decode(image))
            res["image_saved"] = path
        log.append({"action": action, "args": args, "result": res})
        print(f"\n=== {action} {json.dumps(args or {})[:200]} -> ok={res.get('ok')} ({res['_seconds']}s)")
        print(res.get("outcome") or res.get("detail") or res.get("error"))
        if res.get("observation"):
            print(res["observation"][:1200])
        return res

    if a.eval:
        return eval_cases(a, base, token, step, log)
    if a.extras:
        return extras_cases(a, step, log)
    if a.permissions:
        return permission_cases(a, base, token, step, log)
    if a.durability:
        return durability_cases(a, base, token, step, log)
    if a.apps:
        return apps_cases(a, base, token, step, log)
    if a.native_helpers:
        return native_cases(a, base, token, step, log)
    if a.context:
        return context_cases(a, base, token, step, log)
    if a.agent:
        return agent_cases(a, base, token, step, log)
    if a.widgets:
        return widgets_cases(a, base, token, step, log)
    if a.widget_only:
        return report(a, log, widget_only_cases(a, base, token, step, log), "widget-only")
    if a.icon_hidden:
        return report(a, log, icon_hidden_cases(a, base, token, step, log), "icon-hidden")
    if a.tg_widgets:
        return tg_widgets_cases(a, base, token, step, log)
    if a.layout:
        return report(a, log, layout_cases(a, base, token, step, log), "layout")
    if a.tasks_cases:
        if not a.udid:
            ap.error("--tasks-cases needs --udid")
        checks, shots = tasks_review_cases(a, base, token, log, [c.strip() for c in a.tasks_cases.split(",") if c.strip()])
        out = a.shots or a.out
        with open(os.path.join(out, "review-index.json"), "w") as f:
            json.dump(shots, f, indent=1)
        with open(os.path.join(out, "review-checks.json"), "w") as f:
            json.dump(checks, f, indent=1)
        report(a, log, [(c["check"], c["ok"]) for c in checks], "tasks-review")
    if a.tasks:
        if not a.udid:
            ap.error("--tasks needs --udid")
        sys.exit(tasks_cases(a, base, token, step, log))
    if a.offscreen:
        if not (a.udid and a.axe):
            ap.error("--offscreen needs --udid and --axe")
        return offscreen_cases(a, base, token, step, log)
    r = step("open", {"url": a.page}, timeout=120)
    if not r.get("ok"):
        sys.exit(1)
    q = find(r.get("observation"), "search products") or find(r.get("observation"), "type=search")
    r = step("type", {"index": q, "text": "mug", "submit": True})
    add = find(r.get("observation"), "add to cart")
    if add is not None:
        r = step("click", {"index": add})
    r = step("snapshot", {"full": True})
    email = find(r.get("observation"), "email")
    if email is not None:
        step("type", {"index": email, "text": "agent@example.com"})
    step("screenshot", {"annotate": True})
    if not a.keep_open:
        step("close")
    json.dump(log, open(os.path.join(a.out, "smoke-log.json"), "w"), indent=1, ensure_ascii=False)
    print("\nlog:", os.path.join(a.out, "smoke-log.json"))


def eval_cases(a, base, token, step, log):
    started_ms = int(time.time() * 1000)
    other = a.page.replace("127.0.0.1", "localhost")

    def show(label, res):
        keep = {k: res.get(k) for k in ("ok", "error", "outcome", "approval", "origin", "lines", "world", "type", "value",
                                         "console", "duration_ms", "truncated", "http", "_seconds") if k in res}
        print(f"--- {label}\n" + json.dumps(keep, indent=1, ensure_ascii=False))
        return res

    r = step("open", {"url": a.page}, timeout=120)
    if not r.get("ok"):
        sys.exit(1)
    results = {}
    results["1 allowed"] = show("1 allowed (Run Once)", step("eval", {
        "purpose": "Read the page title and count the products, to check the page loaded",
        "code": "console.log('agent eval running on', location.host);\n"
                "console.log('items in the DOM:', document.querySelectorAll('.item').length);\n"
                "console.warn('isolated world sees relayTestShop:', typeof window.relayTestShop);\n"
                "return document.title;"}, timeout=120))
    results["2 denied"] = show("2 denied (Don't Allow)", step("eval", {
        "purpose": "Read the e-mail field", "code": "return document.getElementById('email').value;"}, timeout=120))
    results["3 page world"] = show("3 page world (Allow on This Site)", step("eval", {
        "purpose": "Read the shop's own JavaScript state (window.relayTestShop)", "world": "page",
        "code": "const shop = window.relayTestShop;\nconsole.log('catalog size', shop.items.length);\nreturn shop;"},
        timeout=120))
    results["3b site grant"] = show("3b same origin under the site grant (no sheet)", step("eval", {
        "purpose": "Count the products again", "code": "return window.relayTestShop.items.length;", "world": "page"},
        timeout=60))
    step("navigate", {"url": other}, timeout=60)
    if a.all_sites:
        results["4 refused"] = show("4 every site (*): localhost:8893 asks (Run Once)", step("eval", {
            "purpose": "Read the page title", "code": "return document.title;"}, timeout=120))
    else:
        results["4 refused"] = show("4 refused (localhost:8893 is not allowlisted)", step("eval", {
            "purpose": "Read the page title", "code": "return document.title;"}, timeout=60))
    if not a.keep_open:
        step("close")

    # The plugin's notes in the channel (PostEvalNotes); it posts them just after answering.
    time.sleep(2.0)
    req = urllib.request.Request(f"{base.rstrip('/')}/api/v4/channels/{a.channel}/posts?since={started_ms}",
                                 headers={"Authorization": "Bearer " + token})
    with urllib.request.urlopen(req, timeout=20) as resp:
        posts = json.loads(resp.read())
    notes = sorted((p for p in posts.get("posts", {}).values() if "JavaScript" in p.get("message", "")),
                   key=lambda p: p["create_at"])
    print("\n--- notes posted in the channel")
    for p in notes:
        print(" ", p["message"])
    expect = {"1 allowed": (True, "once"), "2 denied": (False, "denied"), "3 page world": (True, "site"),
              "3b site grant": (True, "site"), "4 refused": (True, "once") if a.all_sites else (False, "refused")}
    bad = [k for k, (ok, approval) in expect.items()
           if bool(results[k].get("ok")) != ok or results[k].get("approval") != approval]
    if results["3 page world"].get("value", {}).get("name") != "Relay Agent Test Shop":
        bad.append("3 page world value")
    if "Relay Agent Test Shop" != results["1 allowed"].get("value") or not results["1 allowed"].get("console"):
        bad.append("1 allowed value/console")
    if not a.all_sites and results["4 refused"].get("error") != "site_not_allowed":
        bad.append("4 refused error")
    os.makedirs(a.out, exist_ok=True)
    json.dump(log, open(os.path.join(a.out, "eval-log.json"), "w"), indent=1, ensure_ascii=False)
    print("\nlog:", os.path.join(a.out, "eval-log.json"))
    print("RESULT:", "all eval cases as expected" if not bad else "unexpected: " + ", ".join(bad))
    sys.exit(1 if bad else 0)


def sim_processes(udid):
    """(the app's pid, its simulator's WebContent pids): WebContent processes of that simulator (children of the
    app's launchd_sim)."""
    rows = [line.split(None, 2) for line in subprocess.run(["ps", "-A", "-o", "pid=,ppid=,command="], capture_output=True,
                                                             text=True).stdout.splitlines()]
    app = next((int(r[0]), int(r[1])) for r in rows if len(r) == 3 and udid in r[2] and r[2].endswith("Telegram.app/Telegram"))
    web = [int(r[0]) for r in rows if len(r) == 3 and int(r[1]) == app[1] and "WebContent" in r[2]]
    return app[0], web


def channel_posts(base, token, channel, since_ms):
    """Messages posted in the channel since `since_ms`, oldest first."""
    status, posts = http(base, token, "GET", f"/api/v4/channels/{channel}/posts?since={since_ms}")
    items = sorted((p for p in (posts.get("posts") or {}).values() if p.get("create_at", 0) >= since_ms),
                   key=lambda p: p["create_at"])
    return [p["message"] for p in items]


WIDGET_CSS = """
body { font: 600 14px -apple-system, system-ui; padding: 12px; box-sizing: border-box; height: 100vh; }
.n { font-size: 32px; font-weight: 700; }
"""

WIDGET_PAGES = {
    # Reads the data at load and never listens: a data push must reload it.
    "naive.html": "<!doctype html><link rel=stylesheet href=w.css><div>naive</div><div class=n id=n>-</div><script>relay.data('n').then((d) => { document.getElementById('n').textContent = d ? d.value : 'none'; relay.widget.ready(); });</script>",
    # Listens: a data push is an event, no reload.
    "listen.html": "<!doctype html><link rel=stylesheet href=w.css><div>listen <span id=size></span></div><div class=n id=n>-</div><script>document.getElementById('size').textContent = relay.widget.size; const show = async () => { const d = await relay.data('n'); document.getElementById('n').textContent = d ? d.value : 'none'; }; relay.onData(show); show().then(() => relay.widget.ready());</script>",
    # Everything a bot gets wrong: taller than its tile, an opaque background, an error, a CSS blur (a push warning).
    "bad.html": "<!doctype html><link rel=stylesheet href=w.css><style>body{background:#fff;-webkit-backdrop-filter:blur(10px)}</style><div style='height:300px'>too tall</div><script>console.log('bad widget here'); undefinedFunction();</script>",
    # Interactive: its button logs a glass in the app's localStorage; a tap elsewhere opens the app.
    "tap.html": "<!doctype html><link rel=stylesheet href=w.css><div>tap</div><div class=n id=n>0</div><button id=b data-relay-action style='font-size:18px;width:100%;height:56px'>+1</button><script>const k='smoke.taps'; const r=()=>document.getElementById('n').textContent=localStorage.getItem(k)||0; document.getElementById('b').onclick=()=>{localStorage.setItem(k,String(Number(localStorage.getItem(k)||0)+1)); r();}; relay.widget.onRefresh(r); r(); relay.widget.ready();</script>",
}

WIDGET_MANIFEST = {"widgets": [
    {"id": "naive", "name": "Naive", "entry": "naive.html", "sizes": ["s"]},
    {"id": "listen", "name": "Listen", "entry": "listen.html", "sizes": ["s", "m"], "open": "/#listen"},
    {"id": "bad", "name": "Bad", "entry": "bad.html", "sizes": ["s"]},
    {"id": "tap", "name": "Tap", "entry": "tap.html", "sizes": ["s"], "interactive": True, "open": "/#taps"},
]}


def tapped_full_screen(manifest):
    """The --widgets, --widget-only and --icon-hidden cases predate expand-in-place (docs/relay-apps-layout.md): their
    apps open full screen on a tap, as they did then; --layout tests the card."""
    if isinstance(manifest, dict) and "open_mode" not in manifest:
        return dict(manifest, open_mode="fullscreen")
    return manifest


def widgets_cases(a, base, token, step, log):
    """--widgets: the Apps tab's widgets (docs/relay-agent-browser.md, "Widgets") through the plugin and the device, no
    model; real touches with --axe.
      1. a bad relay.json is refused (400 bad_manifest, nothing stored); a good one is stored with the widgets in the
         version's info and a backdrop-filter warning
      2. the device puts the four widgets at the top of the tab (after the Browser), marked new
      3. app_report while the app is closed renders every widget: ready (signal), sizes, the bad one's overflow,
         opaque background and error; screenshot "widgets" is the contact sheet (light and dark)
      4. data: the listening widget gets relay:data without a reload, the naive one is reloaded and shows the value
      5. the interactive widget: AXe taps its button (count in localStorage, the tab stays); a tap outside opens the app
      6. a plain widget's tap (the debug remote's, the UI's path) morphs the app open at the widget's route; the
         agent's snapshot works on it; app_report claims it open; close morphs back. Then the morph's geometry and
         hand-over, without and with a minimized browser (which makes the navigation's content shorter than the
         window): the morph starts and lands on the tile's own rect in the window, the tab is under the app at the
         app's size, and every display frame has exactly one picture of the tile (the DEBUG probe)
      7. Size (listen → M), Remove Widget, Show Widget (back at the top)
      8. snapshots on disk; the web process killed: the snapshot shows, the page comes back ready
      9. snapshotOnly: no live pages but the interactive one; back to live
     10. a version without the bad widget drops it; a rollback brings it back; delete removes tiles and snapshots"""
    checks = []

    def check(label, ok, detail=""):
        checks.append((label, bool(ok)))
        print(("PASS " if ok else "FAIL ") + label + (f" — {detail}" if detail and not ok else ""))

    def api(method, path, body=None):
        return http(base, token, method, PLUGIN + "/v1/apps" + path, body, timeout=60)

    def apps_remote(*args):
        out = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-remote.py"),
                              a.udid, "apps"] + list(args), capture_output=True, text=True,
                             env=dict(os.environ, RELAY_REMOTE_TIMEOUT="40"))
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"error": out.stderr.strip() or out.stdout.strip()}
        extra = result.get("extra", {})
        if not result.get("ok"):
            extra["error"] = result.get("error")
        return extra

    def wjs(app_id, widget, code, size=None):
        args = ["do=widget-js", "app=" + app_id, "widget=" + widget, "code=" + code] + (["size=" + size] if size else [])
        return apps_remote(*args).get("value")

    def entry(state, key):
        return next((e for e in state.get("widgets", {}).get("entries", []) if e["key"] == key), {})

    def shot(name):
        screenshot(a.udid, os.path.join(a.out, "widgets-" + name + ".png"))

    def files(manifest, pages):
        out = {"index.html": "<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'><h1 style='margin:90px 20px'>Smoke Widgets</h1><p id=route style='margin:20px'></p><script>document.getElementById('route').textContent='route '+location.hash</script>",
               "w.css": WIDGET_CSS}
        out.update(pages)
        if manifest is not None:
            out["relay.json"] = json.dumps(tapped_full_screen(manifest))
        return {k: base64.b64encode(v.encode()).decode() for k, v in out.items()}

    def wait_for(fn, timeout=8.0, every=0.4):
        end = time.time() + timeout
        value = fn()
        while not value and time.time() < end:
            time.sleep(every)
            value = fn()
        return value

    subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-remote.py"), a.udid, "agent-browser", "do=frames", "on=1"], capture_output=True)
    status, app = api("POST", "", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-widgets", "name": "Smoke Widgets", "icon": "🧩", "color": "#34c759"})
    check("create the app", status == 201)
    app_id = app["id"]
    bad = {"widgets": [{"id": "naive", "entry": "missing.html", "sizes": ["s"]}]}
    status, out = api("POST", f"/{app_id}/versions", {"files": files(bad, WIDGET_PAGES), "message": "bad"})
    check("1. a bad relay.json: 400 bad_manifest naming the problem", status == 400 and out.get("error") == "bad_manifest" and "missing.html is not in the files" in out.get("detail", ""))
    status, out = api("POST", f"/{app_id}/versions", {"files": files(WIDGET_MANIFEST, WIDGET_PAGES), "message": "v1"})
    widgets = (out.get("version") or {}).get("widgets") or []
    check("1. v1 stored with its four widgets in the version's info", status == 200 and out["version"]["id"] == "v1" and [w["id"] for w in widgets] == ["naive", "listen", "bad", "tap"])
    check("1. the push warns about backdrop-filter in the bad widget", any("widget bad" in w and "backdrop-filter" in w for w in out.get("warnings") or []))
    apps_remote("do=tab")
    apps_remote("do=pull")
    state = wait_for(lambda: (lambda s: s if any(i.startswith("widget:" + app_id) for i in s.get("layout", [])) else None)(apps_remote("do=state")), 10)
    layout = (state or {}).get("layout", [])
    top = layout[1:5]
    check("2. the tab: the four widgets right after the Browser, marked new", layout[:1] == ["browser"] and top == [f"widget:{app_id}/naive:s", f"widget:{app_id}/listen:s", f"widget:{app_id}/bad:s", f"widget:{app_id}/tap:s"] and len([k for k in state.get("widgetsFresh", []) if k.startswith(app_id)]) == 4)
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(2.5)
    shot("01-tab")
    r = step("app_report", {"app": app_id, "version": "v1", "wait_ms": 4000, "screenshot": "widgets"}, timeout=40)
    ws = {w["id"]: w for w in r.get("widgets") or []}
    check("3. app_report (app closed): open false and four widget reports", r.get("ok") and r.get("open") is False and set(ws) == {"naive", "listen", "bad", "tap"})
    check("3. every widget rendered and ready (naive: signal)", all(w.get("rendered") for w in ws.values()) and ws.get("naive", {}).get("ready") == "signal")
    bw = ws.get("bad", {})
    check("3. the bad widget: overflows down, opaque background, its error and console", (bw.get("overflow") or {}).get("y") is True and str(bw.get("background", "")).startswith("opaque") and any("undefinedFunction" in e for e in bw.get("errors") or []) and any("bad widget here" in c for c in bw.get("console") or []))
    check("3. sizes and kinds reported (tap interactive, listen s of s/m)", ws.get("tap", {}).get("interactive") is True and ws.get("listen", {}).get("sizes") == ["s", "m"] and ws.get("listen", {}).get("size") == "s")
    check("3. the outcome names the widgets' problems", "bad@s" in r.get("outcome", "") and "overflows" in r.get("outcome", ""))
    check("3. screenshot 'widgets': the contact sheet", bool(r.get("image_saved")))
    # 4. data
    origin = lambda w: wjs(app_id, w, "return performance.timeOrigin")
    before = {w: origin(w) for w in ("naive", "listen")}
    status, _ = api("PUT", f"/{app_id}/data/n", 41)
    seen = wait_for(lambda: wjs(app_id, "listen", "return document.getElementById('n').textContent") == "41" and wjs(app_id, "naive", "return document.getElementById('n').textContent") == "41", 8)
    after = {w: origin(w) for w in ("naive", "listen")}
    check("4. data reached both widgets (41)", status == 200 and seen)
    check("4. the listening widget took the event (no reload), the naive one was reloaded", before["listen"] == after["listen"] and before["naive"] != after["naive"])
    # 5. interactive
    tiles = {t["item"]: t["frame"] for t in apps_remote("do=widgets").get("tiles", [])}
    tframe = tiles.get(f"widget:{app_id}/tap:s")
    if a.axe and tframe:
        x, y, w, h = tframe
        rect = wjs(app_id, "tap", "const r = document.getElementById('b').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]") or [w / 2, h - 40]
        for _ in range(2):
            subprocess.run([a.axe, "tap", "-x", str(int(x + rect[0])), "-y", str(int(y + rect[1])), "--udid", a.udid], capture_output=True)
            time.sleep(0.4)
        count = wait_for(lambda: wjs(app_id, "tap", "return localStorage.getItem('smoke.taps')") == "2", 4)
        st = apps_remote("do=state")
        check("5. AXe: two taps on the widget's button count 2 in the app's localStorage; the tab stays", count and st.get("top") != "RelayAppScreen")
        shot("05-interactive")
        subprocess.run([a.axe, "tap", "-x", str(x + w // 2), "-y", str(y + 22), "--udid", a.udid], capture_output=True)
        st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 6)
        check("5. AXe: a tap outside the button opens the app at the widget's route (#taps)", st and st.get("url", "").endswith("#taps"))
        time.sleep(0.8)
        apps_remote("do=close", "app=" + app_id)
        time.sleep(1.5)
    else:
        print("  (no --axe: the interactive taps are skipped)")
    # 6. tap a plain widget: morph, tools on it, report claims it open, close
    apps_remote("do=tab")
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(0.5)
    apps_remote("do=tap", "app=" + app_id, "widget=listen")
    st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" and (s.get("morph", {}).get("screen", {}).get("state") == "open") else None)(apps_remote("do=state")), 6)
    check("6. a tap on the listen widget morphs its app open at #listen", st and st.get("url", "").endswith("#listen") and st.get("morph", {}).get("screen", {}).get("hasMorph"))
    marks = (st or {}).get("morph", {}).get("last", {})
    print("  morph marks (ms from the tap):", marks)
    r = step("snapshot", {}, timeout=20)
    check("6. the agent's snapshot acts on the app opened from the widget", r.get("ok") and "Smoke Widgets" in visible_text(r.get("observation")))
    r = step("app_report", {"app": app_id, "version": "v1", "wait_ms": 2000}, timeout=20)
    check("6. app_report with the app on top (the tab's tiles out of the window): open, and every widget rendered",
          r.get("open") is not False and r.get("version") == "v1" and len(r.get("widgets") or []) == 4 and all(w.get("rendered") for w in r.get("widgets") or []))
    ctx = remote(a.udid, "context").get("browsing", {})
    check("6. browsing context: the app counts as used", (ctx.get("app") or {}).get("id") == app_id)
    apps_remote("do=close", "app=" + app_id)
    # The screen leaves the top of the stack before the morph's completion writes close_done: wait for both, not
    # for the first and then read the marks once (that raced: close_done came ~1.9 s after the tap on a busy Mac).
    st = wait_for(lambda: (lambda s: s if s.get("top") != "RelayAppScreen" and "close_done" in s.get("morph", {}).get("last", {}) else None)(apps_remote("do=state")), 12)
    check("6. close morphs back to the tab", st, "" if st else f"morph marks {apps_remote('do=morph-state').get('morph', {}).get('last')}")

    def agent_browser(*args):
        subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-remote.py"),
                        a.udid, "agent-browser"] + list(args), capture_output=True, text=True)

    def near(one, other, by=0.5):
        return bool(one) and bool(other) and len(one) == len(other) and all(abs(x - y) <= by for x, y in zip(one, other))

    def morph_round(label, expect_short):
        """One tile -> app -> tile morph of the listen widget; checks where it started and landed and its probes."""
        apps_remote("do=tab")
        apps_remote("do=tab-scroll", "y=-1000")
        time.sleep(1.0)
        apps_remote("do=tap", "app=" + app_id, "widget=listen")
        st = wait_for(lambda: (lambda s: s if (s.get("morph", {}).get("screen", {}).get("state") == "open") and "open" in s.get("morph", {}).get("probe", {}) else None)(apps_remote("do=morph-state")), 8) or {}
        g = st.get("morph", {}).get("geometry", {}).get("open", {})
        opened = st.get("morph", {}).get("probe", {}).get("open", {})
        print(f"  {label}: open geometry {g}")
        short = bool(g.get("appView")) and bool(g.get("window")) and g["appView"][3] < g["window"][3] - 1.0
        check(f"6. {label}: the navigation's content is {'shorter than' if expect_short else 'as tall as'} the window", short == expect_short)
        check(f"6. {label}: the morph starts on the tile (its rect = the tile's own in the window) with the tile hidden",
              near(g.get("rect"), g.get("tile")) and g.get("tileHidden") is True)
        check(f"6. {label}: the tab is under the app at the app's size", near(g.get("grid"), g.get("appView")))
        apps_remote("do=close", "app=" + app_id)
        # The close probe keeps counting for half a second after the hand-over: wait until it has (gone >= 20).
        st = wait_for(lambda: (lambda s: s if s.get("top") != "RelayAppScreen" and s.get("morph", {}).get("probe", {}).get("close", {}).get("phases", {}).get("gone", 0) >= 20 else None)(apps_remote("do=morph-state")), 12) or apps_remote("do=morph-state")
        geometry = st.get("morph", {}).get("geometry", {})
        g, landed = geometry.get("close", {}), geometry.get("landed", {})
        closed = st.get("morph", {}).get("probe", {}).get("close", {})
        print(f"  {label}: close geometry {g}; landed {landed.get('rect')}; probes open {opened} close {closed}")
        check(f"6. {label}: the way back aims at the tile's rect and lands on it, the tab under the app",
              near(g.get("rect"), g.get("tile")) and near(landed.get("rect"), g.get("tile")) and near(g.get("grid"), g.get("appView")))
        check(f"6. {label}: one picture of the tile in every frame (the open's and the close's probes)",
              opened.get("frames", 0) > 5 and opened.get("violations") == 0 and closed.get("frames", 0) > 20 and closed.get("violations") == 0)
        tile = wait_for(lambda: entry(apps_remote("do=widgets"), f"{app_id}/listen:s").get("tile") is True, 6)
        check(f"6. {label}: after the hand-over the tile is the tab's own (shown, in the window)",
              closed.get("phases", {}).get("gone", 0) >= 20 and tile, f"gone frames {closed.get('phases', {}).get('gone', 0)}, tile {tile}")

    morph_round("no minimized browser", False)
    agent_browser("do=browse", "url=about:blank")
    time.sleep(1.5)
    agent_browser("do=minimize")
    minimized = wait_for(lambda: remote(a.udid, "state").get("browsersMinimized") == 1, 5)
    check("6. a browser is minimized under the tab", minimized)
    morph_round("a browser minimized", True)
    shot("6-minimized-browser")
    agent_browser("do=maximize")
    time.sleep(1.2)
    agent_browser("do=close-browser")
    wait_for(lambda: (lambda s: s.get("browsersMinimized") == 0 and s.get("browsersOnStack") == 0)(remote(a.udid, "state")), 5)
    # 7. size, remove, show
    apps_remote("do=widget-size", "app=" + app_id, "widget=listen", "size=m")
    st = wait_for(lambda: (lambda s: s if f"widget:{app_id}/listen:m" in s.get("layout", []) else None)(apps_remote("do=state")), 5)
    ready_m = wait_for(lambda: entry(apps_remote("do=widgets"), f"{app_id}/listen:m").get("ready"), 8)
    rendered_m = wjs(app_id, "listen", "return relay.widget.size + ' ' + innerWidth + 'x' + innerHeight", size="m")
    print("  listen at M:", bool(st), ready_m, rendered_m)
    check("7. Size ▸ Medium: the listen widget is M and renders at M (362×171 on this phone)", st and ready_m and rendered_m == "m 362x171")
    shot("07-size-m")
    apps_remote("do=widget-remove", "app=" + app_id, "widget=naive")
    st = apps_remote("do=state")
    check("7. Remove Widget: gone from the tab, remembered", not any(i.startswith(f"widget:{app_id}/naive") for i in st.get("layout", [])) and f"{app_id}/naive" in st.get("widgetsRemoved", []))
    before = [i for i in st.get("layout", []) if i != "browser"]
    apps_remote("do=widget-show", "app=" + app_id, "widget=naive")
    layout = apps_remote("do=state").get("layout", [])
    naive = f"widget:{app_id}/naive:s"
    # Back at the top: right after the Browser and above every tile that was on the tab before. Another mode's app may
    # put a tile of its own at the top meanwhile (a sync after --tg-widgets did), which says nothing about Show Widget.
    above = [i for i in layout[1:layout.index(naive)] if i in before] if naive in layout else None
    check("7. Show Widget: back at the top", layout[:1] == ["browser"] and above == [], f"head {layout[:4]}")
    # 8. snapshots and a killed web process
    time.sleep(1.5)
    st = apps_remote("do=widgets")
    check("8. snapshots on disk for the shown widgets", all(entry(st, f"{app_id}/{w}").get("snapshotOnDisk") for w in ("listen:m", "bad:s", "tap:s")))
    # The page comes back only in the live window (the viewport ±0.5 screen): other modes' tiles above may have pushed
    # it down, so bring it on screen first.
    apps_remote("do=reveal", "app=" + app_id, "widget=bad")
    time.sleep(1.0)
    killed = apps_remote("do=widget-kill", "app=" + app_id, "widget=bad")
    st = wait_for(lambda: (lambda s: s if any("bad:s: web process ended; the snapshot shows" in l for l in s.get("widgets", {}).get("log", [])) else None)(apps_remote("do=widgets")), 5)
    check("8. web process killed (WebKit's test hook): noticed, the tile falls back to its snapshot", not killed.get("error") and st and entry(st, f"{app_id}/bad:s").get("snapshot"))
    back = wait_for(lambda: entry(apps_remote("do=widgets"), f"{app_id}/bad:s").get("ready"), 20)
    check("8. …and the page comes back ready", back, "" if back else str({k: entry(apps_remote("do=widgets"), f"{app_id}/bad:s").get(k) for k in ("live", "tile", "pageIn", "ready")}))
    # 9. policies
    apps_remote("do=widget-policy", "policy=snapshotOnly")
    time.sleep(3.0)
    live = apps_remote("do=widgets").get("widgets", {}).get("live", [])
    check("9. snapshotOnly: only the interactive widget keeps a live page", [k for k in live if k.startswith(app_id)] == [f"{app_id}/tap:s"])
    apps_remote("do=widget-policy", "policy=live")
    time.sleep(2.0)
    live = apps_remote("do=widgets").get("widgets", {}).get("live", [])
    check("9. live again: the shown widgets are live", len([k for k in live if k.startswith(app_id)]) >= 3)
    # 10. versions and delete
    manifest2 = {"widgets": [w for w in WIDGET_MANIFEST["widgets"] if w["id"] != "bad"]}
    status, out = api("POST", f"/{app_id}/versions", {"files": files(manifest2, WIDGET_PAGES), "message": "v2"})
    gone = wait_for(lambda: not any(i.startswith(f"widget:{app_id}/bad") for i in apps_remote("do=state").get("layout", [])), 8)
    check("10. v2 without the bad widget: its tile goes", status == 200 and gone)
    status, out = api("POST", f"/{app_id}/rollback", {"version": "v1"})
    back = wait_for(lambda: any(i.startswith(f"widget:{app_id}/bad") for i in apps_remote("do=state").get("layout", [])), 8)
    check("10. rollback to v1 (v3): the bad widget is back", status == 200 and back)
    shot("10-after-rollback")
    status, _ = api("DELETE", f"/{app_id}")
    gone = wait_for(lambda: not any(app_id in i for i in apps_remote("do=state").get("layout", [])), 8)
    st = apps_remote("do=widgets")
    check("10. delete: every tile and widget entry of the app is gone", status == 200 and gone and not any(e["key"].startswith(app_id) for e in st.get("widgets", {}).get("entries", [])))
    # 11-17: widget-only apps and "opens": false.
    checks += widget_only_cases(a, base, token, step, log)
    # 18-22: hidden app icons (show_icon).
    checks += icon_hidden_cases(a, base, token, step, log)
    report(a, log, checks, "widgets")


WIDGET_ONLY_PAGES = {
    # Data-driven, plain: a tap on it opens nothing.
    "status.html": "<!doctype html><link rel=stylesheet href=w.css><div>status</div><div class=n id=state>-</div><script>const show = async () => { const d = await relay.data('status'); document.getElementById('state').textContent = d ? d.value.state : 'none'; }; relay.onData(show); show().then(() => relay.widget.ready());</script>",
    # Interactive: its button counts in the app's localStorage; a tap beside it opens nothing.
    "streak.html": "<!doctype html><link rel=stylesheet href=w.css><div>streak <span id=opens></span></div><div class=n id=n>0</div><button id=b style='font-size:18px;width:100%;height:56px'>+1</button><script>document.getElementById('opens').textContent = 'opens=' + relay.widget.opens; const k='smoke.streak'; const r=()=>document.getElementById('n').textContent=localStorage.getItem(k)||0; document.getElementById('b').onclick=()=>{localStorage.setItem(k,String(Number(localStorage.getItem(k)||0)+1)); r();}; relay.widget.onRefresh(r); r(); relay.widget.ready();</script>",
}

WIDGET_ONLY_MANIFEST = {"page": False, "widgets": [
    {"id": "status", "name": "Status", "entry": "status.html", "sizes": ["s", "m"]},
    {"id": "streak", "name": "Streak", "entry": "streak.html", "sizes": ["s"], "interactive": True},
]}


def widget_only_cases(a, base, token, step, log):
    """--widgets 11-17 (also alone: --widget-only): widget-only apps (docs/relay-agent-browser.md, "Widget-only apps").
     11. a widget-only app (relay.json "page": false, no index.html) is stored (version page false, widgets opens
         false); the tab shows its two widgets and no icon tile
     12. a real tap (AXe) on its plain widget does not morph or open anything (the debug remote's tap says opens false)
     13. the interactive widget: AXe taps its button (counts in localStorage, relay.widget.opens false); a tap beside
         the button opens nothing
     14. the long-press menu (real, AXe) and the debug remote's: Size, Remove Widget, Ask, Reset Data, Delete, no Open
     15. a data push refreshes the plain widget (relay.onData)
     16. Remove Widget on both: the app's icon comes back as the way to them; a real tap on it brings them back and the
         icon goes; app_open answers no_page
     17. "opens": false on one widget of an app with a page: its icon stays, a tap on that widget opens nothing, the
         icon opens the app; then delete both apps: no tiles left
    Screenshots and index.json go to --shots/widget-only (default --out)."""
    out = os.path.join(a.shots or a.out, "widget-only") if not (a.shots or "").rstrip("/").endswith("widget-only") else a.shots
    os.makedirs(out, exist_ok=True)
    tools = os.path.dirname(os.path.abspath(__file__))
    checks, shots = [], []

    def check(label, ok, detail=""):
        checks.append((label, bool(ok)))
        print(("PASS " if ok else "FAIL ") + label + (f" — {detail}" if detail else ""))
        return ok

    def api(method, path, body=None):
        return http(base, token, method, PLUGIN + "/v1/apps" + path, body, timeout=60)

    def apps_remote(*args):
        r = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid, "apps"] + list(args),
                           capture_output=True, text=True, env=dict(os.environ, RELAY_REMOTE_TIMEOUT="40"))
        try:
            result = json.loads(r.stdout)
        except ValueError:
            return {"error": r.stderr.strip() or r.stdout.strip()}
        extra = result.get("extra", {})
        if not result.get("ok"):
            extra["error"] = result.get("error")
        return extra

    def wjs(app_id, widget, code, size=None):
        args = ["do=widget-js", "app=" + app_id, "widget=" + widget, "code=" + code] + (["size=" + size] if size else [])
        return apps_remote(*args).get("value")

    def wait_for(fn, timeout=8.0, every=0.4):
        end = time.time() + timeout
        value = fn()
        while not value and time.time() < end:
            time.sleep(every)
            value = fn()
        return value

    def shot(name, note):
        path = os.path.join(out, name)
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", path], capture_output=True)
        shots.append({"file": name, "note": note})
        print("  screenshot:", path)

    def axe(*args):
        return subprocess.run([a.axe, *[str(x) for x in args], "--udid", a.udid], capture_output=True, text=True)

    def tiles():
        return {t["item"]: t["frame"] for t in apps_remote("do=widgets").get("tiles", [])}

    def layout():
        return apps_remote("do=state").get("layout", [])

    def files(manifest, pages, index=False):
        out_files = {"w.css": WIDGET_CSS, "relay.json": json.dumps(tapped_full_screen(manifest))}
        out_files.update(pages)
        if index:
            out_files["index.html"] = "<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'><h1 style='margin:90px 20px'>Smoke Opens</h1><p id=route style='margin:20px'></p><script>document.getElementById('route').textContent='route '+location.hash</script>"
        return {k: base64.b64encode(v.encode()).decode() for k, v in out_files.items()}

    def no_open_after(fn, label):
        """Runs fn (a tap); true when no app screen came up and no morph started."""
        before = apps_remote("do=morph-state").get("morph", {}).get("last")
        fn()
        time.sleep(1.5)
        st = apps_remote("do=state")
        after = st.get("morph", {}).get("last")
        ok = st.get("top") != "RelayAppScreen" and after == before
        if not ok:
            print(f"  {label}: top {st.get('top')}, morph marks before {before} after {after}")
        return ok

    def tap_frame(frame, dx=None, dy=None):
        x, y, w, h = frame
        axe("tap", "-x", int(x + (w / 2 if dx is None else dx)), "-y", int(y + (h / 2 if dy is None else dy)))

    if not a.axe:
        print("  (widget-only cases need --axe: real taps)")
        return checks
    apps_remote("do=tab")
    status, app = api("POST", "", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-pulse", "name": "Smoke Pulse", "icon": "💓", "color": "#ff2d55"})
    check("11. create the widget-only app", status == 201, str(status))
    app_id = app.get("id", "smoke-pulse")
    status, pushed = api("POST", f"/{app_id}/versions", {"files": files(WIDGET_ONLY_MANIFEST, WIDGET_ONLY_PAGES), "message": "widget-only"})
    version = pushed.get("version") or {}
    check("11. pushed without index.html: stored, version page false, both widgets opens false",
          status == 200 and version.get("page") is False and [w.get("opens") for w in version.get("widgets") or []] == [False, False], f"{status} {pushed.get('detail', '')}")
    apps_remote("do=pull")
    lay = wait_for(lambda: (lambda l: l if f"widget:{app_id}/status:s" in l and f"widget:{app_id}/streak:s" in l else None)(layout()), 10) or []
    st = apps_remote("do=state")
    manifest = (st.get("manifests") or {}).get(app_id, {})
    check("11. the tab: both widgets, no icon tile for the app", bool(lay) and f"app:{app_id}" not in lay, str([i for i in lay if app_id in i]))
    check("11. the device read it as widget-only (page false, both widgets do not open)", manifest.get("page") is False and sorted(manifest.get("noOpen") or []) == ["status", "streak"], str(manifest))
    entry_ = next((x for x in st.get("apps") or [] if x.get("id") == app_id), {})
    check("11. no New badge for it (it can never be opened to clear one; the tab's count leaves it out)", entry_.get("badge") == "", str(entry_.get("badge")))
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(2.5)
    shot("11-tab.png", "the widget-only app on the Apps tab: two widgets (Status S, Streak S), no icon tile")
    # 12. a real tap on the plain widget
    t = tiles()
    frame = t.get(f"widget:{app_id}/status:s")
    check("12. the plain widget's tile has a frame", bool(frame), str(frame))
    if frame:
        check("12. AXe: a tap on the plain widget opens nothing (no app screen, no morph)", no_open_after(lambda: tap_frame(frame), "12"))
        shot("12-after-tap.png", "after a real tap on the Status widget: still the Apps tab")
    r = apps_remote("do=tap", "app=" + app_id, "widget=status")
    check("12. the debug remote's tap (the UI's path) says opens false", r.get("opens") is False and apps_remote("do=state").get("top") != "RelayAppScreen", f"opens {r.get('opens')} {r.get('error') or ''}")
    # 13. the interactive widget
    frame = t.get(f"widget:{app_id}/streak:s")
    if frame:
        rect = wjs(app_id, "streak", "const r = document.getElementById('b').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]") or [frame[2] / 2, frame[3] - 40]
        for _ in range(2):
            tap_frame(frame, rect[0], rect[1])
            time.sleep(0.4)
        count = wait_for(lambda: wjs(app_id, "streak", "return localStorage.getItem('smoke.streak')") == "2", 4)
        check("13. AXe: two taps on the interactive widget's button count 2 in localStorage", count, str(wjs(app_id, "streak", "return localStorage.getItem('smoke.streak')")))
        check("13. relay.widget.opens is false in the widget", wjs(app_id, "streak", "return String(relay.widget.opens)") == "false")
        check("13. AXe: a tap beside the button opens nothing", no_open_after(lambda: tap_frame(frame, frame[2] / 2, 22), "13"))
        wjs(app_id, "streak", "relay.widget.open('/x'); return 1")
        time.sleep(0.8)
        r = step("app_report", {"app": app_id, "wait_ms": 2000}, timeout=30)
        streak = next((w for w in r.get("widgets") or [] if w.get("id") == "streak"), {})
        check("13. relay.widget.open in it opens nothing and warns in its console (the report shows it)",
              apps_remote("do=state").get("top") != "RelayAppScreen" and any("does not open its app" in line for line in streak.get("console") or []), str(streak.get("console")))
        shot("13-interactive.png", "the Streak widget after two taps on its button (2); a tap beside it opened nothing")
    else:
        check("13. the interactive widget's tile has a frame", False)
    # 14. the menu
    menu = apps_remote("do=widget-menu", "app=" + app_id, "widget=status").get("menu") or []
    print("  menu:", menu)
    check("14. the widget's menu: Size, Remove Widget, Ask, Reset Data, Delete and no Open",
          any(m.startswith("Size ▸") for m in menu) and "Remove Widget" in menu and "Delete" in menu and "Reset Data" in menu and not any(m.startswith("Open") for m in menu), str(menu))
    frame = tiles().get(f"widget:{app_id}/status:s")
    if frame:
        axe("touch", "-x", int(frame[0] + frame[2] / 2), "-y", int(frame[1] + frame[3] / 2), "--down", "--up", "--delay", "1.2")
        time.sleep(1.2)
        ui = axe("describe-ui").stdout
        shot("14-menu.png", "the long-press menu of the widget-only app's Status widget: no Open")
        check("14. AXe long press: the real menu shows Remove Widget and no Open", "Remove Widget" in ui and '"Open' not in ui and "Open Smoke" not in ui)
        axe("tap", "-x", 30, "-y", 120)
        time.sleep(1.0)
        if "Remove Widget" in axe("describe-ui").stdout:
            axe("key", "41")  # escape
            time.sleep(0.8)
    # 15. data
    status, _ = api("PUT", f"/{app_id}/data/status", {"state": "UP-42"})
    seen = wait_for(lambda: wjs(app_id, "status", "return document.getElementById('state').textContent") == "UP-42", 8)
    check("15. a data push refreshes the plain widget (relay.onData)", status == 200 and seen)
    time.sleep(1.0)
    shot("15-data.png", "the Status widget after a data push: UP-42")
    # 16. remove both: the fallback icon; its tap brings them back; app_open no_page
    apps_remote("do=widget-remove", "app=" + app_id, "widget=status")
    lay = layout()
    check("16. Remove Widget on one: still no icon (the other widget is there)", f"app:{app_id}" not in lay and f"widget:{app_id}/streak:s" in lay, str([i for i in lay if app_id in i]))
    apps_remote("do=widget-remove", "app=" + app_id, "widget=streak")
    lay = layout()
    check("16. Remove Widget on the last one: the app's icon comes back", f"app:{app_id}" in lay and not any(i.startswith(f"widget:{app_id}") for i in lay), str([i for i in lay if app_id in i]))
    menu = apps_remote("do=widget-menu", "app=" + app_id).get("menu") or []
    check("16. the icon's menu has Show Widget and Delete", any(m.startswith("Show Widget ▸") for m in menu) and "Delete" in menu, str(menu))
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(1.5)
    shot("16-icon.png", "both widgets removed: the app's icon is the way back to them")
    frame = tiles().get(f"app:{app_id}")
    if frame:
        check("16. AXe: a tap on the icon opens nothing", no_open_after(lambda: tap_frame(frame, frame[2] / 2, 30), "16"))
        lay = wait_for(lambda: (lambda l: l if f"widget:{app_id}/status:s" in l else None)(layout()), 5) or layout()
        check("16. …and brings both widgets back, the icon goes", f"widget:{app_id}/status:s" in lay and f"widget:{app_id}/streak:s" in lay and f"app:{app_id}" not in lay, str([i for i in lay if app_id in i]))
        time.sleep(1.5)
        shot("16-back.png", "after a tap on the icon: both widgets back, no icon")
    else:
        check("16. the icon has a frame", False)
    r = step("app_open", {"app": app_id}, timeout=30)
    check("16. app_open on a widget-only app: no_page", r.get("ok") is False and r.get("error") == "no_page", str(r.get("error")))
    r = step("app_report", {"app": app_id, "wait_ms": 3000}, timeout=30)
    check("16. app_report: open false, page false, both widgets rendered with opens false",
          r.get("open") is False and r.get("page") is False and len(r.get("widgets") or []) == 2 and all(w.get("rendered") and w.get("opens") is False for w in r.get("widgets") or []),
          str([(w.get("id"), w.get("rendered"), w.get("opens")) for w in r.get("widgets") or []]))
    # 17. "opens": false in an app with a page
    status, other = api("POST", "", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-opens", "name": "Smoke Opens", "icon": "🚪", "color": "#5856d6"})
    other_id = other.get("id", "smoke-opens")
    manifest2 = {"widgets": [{"id": "quiet", "name": "Quiet", "entry": "status.html", "sizes": ["s"], "opens": False},
                             {"id": "loud", "name": "Loud", "entry": "status.html", "sizes": ["s"], "open": "/#loud"}]}
    status, pushed = api("POST", f"/{other_id}/versions", {"files": files(manifest2, WIDGET_ONLY_PAGES, index=True), "message": "opens false"})
    check("17. an app with a page and one widget opens false: stored", status == 200 and (pushed.get("version") or {}).get("page") is None and [w.get("opens") for w in (pushed.get("version") or {}).get("widgets") or []] == [False, None])
    apps_remote("do=pull")
    lay = wait_for(lambda: (lambda l: l if f"widget:{other_id}/quiet:s" in l else None)(layout()), 10) or []
    check("17. its icon stays on the tab", f"app:{other_id}" in lay, str([i for i in lay if other_id in i]))
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(2.0)
    shot("17-opens-false.png", "Smoke Opens: Quiet (opens false), Loud and the app's icon")
    t = tiles()
    frame = t.get(f"widget:{other_id}/quiet:s")
    if frame:
        check("17. AXe: a tap on the opens-false widget opens nothing", no_open_after(lambda: tap_frame(frame), "17"))
    frame = t.get(f"app:{other_id}")
    if frame:
        tap_frame(frame, frame[2] / 2, 30)
        st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 6)
        check("17. AXe: a tap on the app's icon still opens the app", bool(st))
        time.sleep(1.0)
        shot("17-icon-opens.png", "the icon of Smoke Opens opened the app")
        apps_remote("do=close", "app=" + other_id)
        wait_for(lambda: apps_remote("do=state").get("top") != "RelayAppScreen", 6)
    frame = tiles().get(f"widget:{other_id}/loud:s")
    if frame:
        tap_frame(frame)
        st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 6)
        check("17. AXe: a tap on its other widget still morphs into the app at its route", bool(st) and str(st.get("url", "")).endswith("#loud"), str((st or {}).get("url")))
        time.sleep(0.8)
        apps_remote("do=close", "app=" + other_id)
        wait_for(lambda: apps_remote("do=state").get("top") != "RelayAppScreen", 6)
    for victim in (app_id, other_id):
        api("DELETE", f"/{victim}")
    gone = wait_for(lambda: not any(app_id in i or other_id in i for i in layout()), 10)
    check("17. delete: no tile of either app left", gone)
    shot("17-deleted.png", "both smoke apps deleted")
    json.dump({"mode": "widget-only", "checks": [{"check": l, "ok": ok} for l, ok in checks], "shots": shots},
              open(os.path.join(out, "index.json"), "w"), indent=1, ensure_ascii=False)
    print("index:", os.path.join(out, "index.json"))
    return checks


def icon_hidden_cases(a, base, token, step, log):
    """--widgets 18-22 (also alone: --icon-hidden): hidden app icons (docs/relay-agent-browser.md, "Hidden app icons").
     18. an app with a page and relay.json "show_icon": false: its two widgets, no icon tile (the device reads it)
     19. a real tap (AXe) on its widget morphs the app open at the widget's route; close
     20. the widget's real long-press menu has Show Icon and Open <app>; tapping Show Icon puts the icon right after
         the app's widgets; the icon's real menu has Hide Icon, and tapping it hides the icon again
     21. the bot hides another app's icon on its record (PATCH show_icon: false, no new version) and shows it again
         (null); a hide without a widget is refused (no_widgets)
     22. the widget that opens the app removed (the other says "opens": false): the icon comes back, with no Hide
         Icon; every widget removed: a real tap on the icon opens the app; delete both apps
    Screenshots and index.json go to --shots/icon-hidden (default --out)."""
    root = a.shots or a.out
    out = root if root.rstrip("/").endswith("icon-hidden") else os.path.join(root, "icon-hidden")
    os.makedirs(out, exist_ok=True)
    tools = os.path.dirname(os.path.abspath(__file__))
    checks, shots = [], []

    def check(label, ok, detail=""):
        checks.append((label, bool(ok)))
        print(("PASS " if ok else "FAIL ") + label + (f" — {detail}" if detail and not ok else ""))
        return ok

    def api(method, path, body=None):
        return http(base, token, method, PLUGIN + "/v1/apps" + path, body, timeout=60)

    def apps_remote(*args):
        r = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid, "apps"] + list(args),
                           capture_output=True, text=True, env=dict(os.environ, RELAY_REMOTE_TIMEOUT="40"))
        try:
            result = json.loads(r.stdout)
        except ValueError:
            return {"error": r.stderr.strip() or r.stdout.strip()}
        extra = result.get("extra", {})
        if not result.get("ok"):
            extra["error"] = result.get("error")
        return extra

    def wait_for(fn, timeout=8.0, every=0.4):
        end = time.time() + timeout
        value = fn()
        while not value and time.time() < end:
            time.sleep(every)
            value = fn()
        return value

    def shot(name, note):
        path = os.path.join(out, name)
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", path], capture_output=True)
        shots.append({"file": name, "note": note})
        print("  screenshot:", path)

    def axe(*args):
        return subprocess.run([a.axe, *[str(x) for x in args], "--udid", a.udid], capture_output=True, text=True)

    def axe_tap_label(label):
        return subprocess.run([sys.executable, os.path.join(tools, "relay-axe.py"), a.udid, "tap", label, "--exact"],
                              capture_output=True, text=True, env=dict(os.environ, AXE=a.axe)).returncode == 0

    def tiles():
        return {t["item"]: t["frame"] for t in apps_remote("do=widgets").get("tiles", [])}

    def layout():
        return apps_remote("do=state").get("layout", [])

    def long_press(frame):
        axe("touch", "-x", int(frame[0] + frame[2] / 2), "-y", int(frame[1] + min(frame[3], 120) / 2), "--down", "--up", "--delay", "1.2")
        time.sleep(1.2)

    def dismiss_menu():
        axe("tap", "-x", 30, "-y", 120)
        time.sleep(1.0)

    def close_app(app_id):
        apps_remote("do=close", "app=" + app_id)
        wait_for(lambda: (lambda s: s.get("top") != "RelayAppScreen" and "close_done" in s.get("morph", {}).get("last", {}))(apps_remote("do=state")), 12)
        time.sleep(0.8)

    def files(manifest, index=True):
        out_files = {"w.css": WIDGET_CSS, "relay.json": json.dumps(tapped_full_screen(manifest)),
                     "a.html": "<!doctype html><link rel=stylesheet href=w.css><div>quiet a</div><div class=n>A</div><script>relay.widget.ready()</script>",
                     "b.html": "<!doctype html><link rel=stylesheet href=w.css><div>quiet b</div><div class=n>B</div><script>relay.widget.ready()</script>"}
        if index:
            out_files["index.html"] = "<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'><h1 style='margin:90px 20px'>Quiet</h1><p id=route style='margin:20px'></p><script>document.getElementById('route').textContent='route '+location.hash</script>"
        return {k: base64.b64encode(v.encode()).decode() for k, v in out_files.items()}

    if not a.axe:
        print("  (icon-hidden cases need --axe: real taps)")
        return checks
    apps_remote("do=tab")
    # 18
    status, app = api("POST", "", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-quiet", "name": "Smoke Quiet", "icon": "🤫", "color": "#af52de"})
    check("18. create the app", status == 201, str(status))
    app_id = app.get("id", "smoke-quiet")
    manifest = {"show_icon": False, "widgets": [{"id": "a", "name": "A", "entry": "a.html", "sizes": ["s"], "open": "/#a"},
                                                {"id": "b", "name": "B", "entry": "b.html", "sizes": ["s"], "opens": False}]}
    status, pushed = api("POST", f"/{app_id}/versions", {"files": files(manifest), "message": "show_icon false"})
    check("18. pushed with show_icon false: stored, the version says so, the page stays", status == 200 and (pushed.get("version") or {}).get("show_icon") is False and (pushed.get("version") or {}).get("page") is None, str(status))
    apps_remote("do=pull")
    lay = wait_for(lambda: (lambda l: l if f"widget:{app_id}/a:s" in l and f"widget:{app_id}/b:s" in l else None)(layout()), 10) or []
    m = (apps_remote("do=state").get("manifests") or {}).get(app_id, {})
    check("18. the tab: both widgets, no icon tile", bool(lay) and f"app:{app_id}" not in lay, str([i for i in lay if app_id in i]))
    check("18. the device read it (page true, showIcon false, iconHidden)", m.get("page") is True and m.get("showIcon") is False and m.get("iconHidden") is True, str(m))
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(2.0)
    shot("18-tab.png", "Smoke Quiet: its two widgets (quiet a, quiet b), no icon tile")
    # 19
    frame = tiles().get(f"widget:{app_id}/a:s")
    if frame:
        axe("tap", "-x", int(frame[0] + frame[2] / 2), "-y", int(frame[1] + frame[3] / 2))
        st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 8)
        check("19. AXe: a tap on the widget opens the app at its route (#a)", st and str(st.get("url", "")).endswith("#a"), str((st or {}).get("url")))
        time.sleep(0.8)
        shot("19-opened.png", "the app opened from its widget (route #a)")
        close_app(app_id)
    else:
        check("19. the widget has a frame", False)
    # 20
    menu = apps_remote("do=widget-menu", "app=" + app_id, "widget=b").get("menu") or []
    check("20. the widget's menu: Open Smoke Quiet and Show Icon", "Open Smoke Quiet" in menu and "Show Icon" in menu, str(menu))
    frame = tiles().get(f"widget:{app_id}/b:s")
    if frame:
        long_press(frame)
        shot("20-widget-menu.png", "the long-press menu of a widget of an app without an icon: Open Smoke Quiet, Show Icon")
        tapped = axe_tap_label("Show Icon")
        time.sleep(1.5)
        lay = layout()
        mine = [i for i in lay if app_id in i]
        check("20. AXe: Show Icon puts the icon right after the app's widgets", tapped and mine[-1:] == [f"app:{app_id}"] and lay.index(f"app:{app_id}") == lay.index(mine[-2]) + 1, str(mine))
        shot("20-icon-shown.png", "after Show Icon: the icon right after the app's widgets")
        icon_menu = apps_remote("do=widget-menu", "app=" + app_id).get("menu") or []
        check("20. the icon's menu has Hide Icon", "Hide Icon" in icon_menu, str(icon_menu))
        iframe = tiles().get(f"app:{app_id}")
        if iframe:
            long_press(iframe)
            shot("20-icon-menu.png", "the icon's long-press menu: Hide Icon")
            tapped = axe_tap_label("Hide Icon")
            time.sleep(1.5)
            check("20. AXe: Hide Icon removes it again", tapped and f"app:{app_id}" not in layout())
        else:
            check("20. the icon has a frame", False)
        if any("Show Icon" in l or "Hide Icon" in l for l in [axe("describe-ui").stdout]):
            dismiss_menu()
    else:
        check("20. the widget has a frame", False)
    # 21: the bot's setting on another app
    status, other = api("POST", "", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-loud", "name": "Smoke Loud", "icon": "📣", "color": "#ff9500"})
    other_id = other.get("id", "smoke-loud")
    status, res = api("PATCH", f"/{other_id}", {"show_icon": False})
    check("21. hiding the icon of an app without a version is refused (no_widgets)", status == 400 and res.get("error") == "no_widgets", f"{status} {res.get('error')}")
    api("POST", f"/{other_id}/versions", {"files": files({"widgets": [{"id": "a", "name": "A", "entry": "a.html", "sizes": ["s"]}]}), "message": "v1"})
    apps_remote("do=pull")
    wait_for(lambda: f"app:{other_id}" in layout() and f"widget:{other_id}/a:s" in layout(), 10)
    status, res = api("PATCH", f"/{other_id}", {"show_icon": False})
    gone = wait_for(lambda: f"app:{other_id}" not in layout(), 10)
    st = apps_remote("do=state")
    head = next((x.get("head") for x in st.get("apps", []) if x.get("id") == other_id), None)
    check("21. PATCH show_icon false: the icon goes, no new version (v1 stays)", status == 200 and res.get("show_icon") is False and gone and head == "v1", f"{status} head {head}")
    shot("21-bot-hid.png", "Smoke Loud's icon hidden by the bot (its widget stays)")
    status, res = api("PATCH", f"/{other_id}", {"show_icon": None})
    back = wait_for(lambda: f"app:{other_id}" in layout(), 10)
    check("21. PATCH show_icon null: the icon is back", status == 200 and "show_icon" not in res and back)
    # 22: a (it opens the app) removed: b says "opens": false, so it does not stand in for the icon.
    apps_remote("do=widget-remove", "app=" + app_id, "widget=a")
    lay = layout()
    check("22. the widget that opens the app removed: the icon is back although b (opens: false) is still there",
          f"app:{app_id}" in lay and f"widget:{app_id}/b:s" in lay, str([i for i in lay if app_id in i]))
    check("22. …and its menu offers no Hide Icon", "Hide Icon" not in (apps_remote("do=widget-menu", "app=" + app_id).get("menu") or []))
    apps_remote("do=widget-remove", "app=" + app_id, "widget=b")
    lay = layout()
    check("22. every widget removed: the icon comes back", f"app:{app_id}" in lay and not any(i.startswith(f"widget:{app_id}") for i in lay), str([i for i in lay if app_id in i]))
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(1.5)
    iframe = tiles().get(f"app:{app_id}")
    if iframe:
        axe("tap", "-x", int(iframe[0] + iframe[2] / 2), "-y", int(iframe[1] + 30))
        st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 8)
        check("22. AXe: a tap on that icon opens the app (it has a page)", bool(st))
        time.sleep(0.8)
        shot("22-icon-opens.png", "the icon that came back opens the app")
        close_app(app_id)
    else:
        check("22. the icon has a frame", False)
    for victim in (app_id, other_id):
        api("DELETE", f"/{victim}")
    gone = wait_for(lambda: not any(app_id in i or other_id in i for i in layout()), 10)
    check("22. delete: no tile of either app left", gone)
    json.dump({"mode": "icon-hidden", "checks": [{"check": l, "ok": ok} for l, ok in checks], "shots": shots},
              open(os.path.join(out, "index.json"), "w"), indent=1, ensure_ascii=False)
    print("index:", os.path.join(out, "index.json"))
    return checks


def layout_cases(a, base, token, step, log):
    """--layout (docs/relay-apps-layout.md): the Apps tab's card, open modes and the bot's layout.
      1. two apps (smoke-cards: a page, widgets a s|m and b s; smoke-pulse: widget-only, widget x): widgets fill their
         glass, no name under them (S square, the home screen's proportions), icons keep theirs
      2. default open modes: widgets expand, icons open full screen
      3. AXe: a tap on widget a expands it in place (a card over the tab, no app screen); the frame probe
      4. AXe: a tap on the dim collapses it back into the tile
      5. AXe: a swipe down on the card collapses it
      6. AXe: the card's Full Screen button opens the same app full screen; ✕ morphs it back into the tile
      7. AXe: a tap on the icon opens the app full screen (an icon's default)
      8. the bot's layout (PUT /v1/layout): order, sizes, hidden tiles; the device applies it once and reports back
      9. the person's Move to Top after it stays (also through a pull); the bot sees changed_by_person
     10. the bot's next revision wins again
     11. open_mode on the record (PATCH): fullscreen turns the widget tap into a full-screen open; the person's Tap
         Opens ▸ Card wins on the device; a changed record value drops it
     12. the device reports form / size class / screen / model; a revision for the other form is not applied
     13. a device:<own id> revision is applied
     14. per-device open_modes without tiles: full screen here, the arrangement stays
     15. widgets_first: widgets before icons
     16. POST /v1/layout/generate for this device: applied; then one plain layout for all, delete both apps
    Screenshots and index.json go to --shots/layout (default --out)."""
    root = a.shots or a.out
    out = root if root.rstrip("/").endswith("layout") else os.path.join(root, "layout")
    os.makedirs(out, exist_ok=True)
    tools = os.path.dirname(os.path.abspath(__file__))
    checks, shots, probes = [], [], {}

    def check(label, ok, detail=""):
        checks.append((label, bool(ok)))
        print(("PASS " if ok else "FAIL ") + label + (f" — {detail}" if detail and not ok else ""))
        return ok

    def api(method, path, body=None):
        return http(base, token, method, PLUGIN + path, body, timeout=60)

    def apps_remote(*args):
        r = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid, "apps"] + list(args),
                           capture_output=True, text=True, env=dict(os.environ, RELAY_REMOTE_TIMEOUT="40"))
        try:
            result = json.loads(r.stdout)
        except ValueError:
            return {"error": r.stderr.strip() or r.stdout.strip()}
        extra = result.get("extra", {})
        if not result.get("ok"):
            extra["error"] = result.get("error")
        return extra

    def wait_for(fn, timeout=8.0, every=0.4):
        end = time.time() + timeout
        value = fn()
        while not value and time.time() < end:
            time.sleep(every)
            value = fn()
        return value

    def shot(name, note):
        path = os.path.join(out, name)
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", path], capture_output=True)
        shots.append({"file": name, "note": note})
        print("  screenshot:", path)

    def axe(*args):
        return subprocess.run([a.axe, *[str(x) for x in args], "--udid", a.udid], capture_output=True, text=True)

    def axe_tap_label(label):
        return subprocess.run([sys.executable, os.path.join(tools, "relay-axe.py"), a.udid, "tap", label, "--exact"],
                              capture_output=True, text=True, env=dict(os.environ, AXE=a.axe)).returncode == 0

    def tiles():
        return {t["item"]: t["frame"] for t in apps_remote("do=widgets").get("tiles", [])}

    def layout():
        return apps_remote("do=state").get("layout", [])

    def card():
        return apps_remote("do=card-state").get("card", {})

    def card_state():
        return (card().get("card") or {}).get("state")

    def tap_tile(item):
        frame = tiles().get(item)
        if not frame:
            return False
        axe("tap", "-x", int(frame[0] + frame[2] / 2), "-y", int(frame[1] + min(frame[3], 150) / 2))
        return True

    def close_app():
        apps_remote("do=close", "app=" + app_id)
        wait_for(lambda: (lambda s: s.get("top") != "RelayAppScreen" and "close_done" in s.get("morph", {}).get("last", {}))(apps_remote("do=state")), 12)
        time.sleep(0.8)

    def files(manifest, index=True):
        out_files = {"w.css": WIDGET_CSS, "relay.json": json.dumps(manifest),
                     "a.html": "<!doctype html><link rel=stylesheet href=w.css><div>cards a</div><div class=n>A</div><script>relay.widget.ready()</script>",
                     "b.html": "<!doctype html><link rel=stylesheet href=w.css><div>cards b</div><div class=n>B</div><script>relay.widget.ready()</script>",
                     "x.html": "<!doctype html><link rel=stylesheet href=w.css><div>pulse</div><div class=n>X</div><script>relay.widget.ready()</script>"}
        if index:
            out_files["index.html"] = ("<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'>"
                                       "<style>body{font:17px -apple-system;margin:0;padding:56px 20px;background:linear-gradient(#e0f0ff,#fff)}"
                                       "html.relay-card body{background:linear-gradient(#ffe9d6,#fff)}li{padding:14px 0;border-bottom:1px solid #0001}</style>"
                                       "<h1>Cards</h1><p id=route></p><p id=pres></p><ul>" + "".join(f"<li>Row {i}</li>" for i in range(1, 40)) + "</ul>"
                                       "<script>document.getElementById('route').textContent='route '+location.hash;"
                                       "function p(){document.getElementById('pres').textContent='presentation '+(window.relay&&relay.presentation)}"
                                       "addEventListener('relay:presentation',p);p()</script>")
        return {k: base64.b64encode(v.encode()).decode() for k, v in out_files.items()}

    if not a.axe:
        print("  (layout cases need --axe: real taps)")
        return checks
    apps_remote("do=tab")
    # 1
    status, app = api("POST", "/v1/apps", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-cards", "name": "Smoke Cards", "icon": "🃏", "color": "#2a9df4"})
    check("1. create smoke-cards", status == 201, str(status))
    app_id = app.get("id", "smoke-cards")
    manifest = {"widgets": [{"id": "a", "name": "A", "entry": "a.html", "sizes": ["s", "m"], "open": "/#a"},
                            {"id": "b", "name": "B", "entry": "b.html", "sizes": ["s"], "open": "/#b"}]}
    status, pushed = api("POST", f"/v1/apps/{app_id}/versions", {"files": files(manifest), "message": "cards v1"})
    check("1. pushed smoke-cards", status == 200, str(status))
    status, pulse = api("POST", "/v1/apps", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-pulse", "name": "Smoke Pulse", "icon": "💓", "color": "#ff2d55"})
    pulse_id = pulse.get("id", "smoke-pulse")
    status, _ = api("POST", f"/v1/apps/{pulse_id}/versions", {"files": files({"page": False, "widgets": [{"id": "x", "name": "X", "entry": "x.html", "sizes": ["s"]}]}, index=False), "message": "pulse v1"})
    check("1. pushed smoke-pulse (widget-only)", status == 200, str(status))
    apps_remote("do=pull")
    wait_for(lambda: all(k in layout() for k in (f"widget:{app_id}/a:s", f"widget:{app_id}/b:s", f"app:{app_id}", f"widget:{pulse_id}/x:s")), 12)
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(2.0)
    t = tiles()
    fa = t.get(f"widget:{app_id}/a:s") or [0, 0, 0, 0]
    wide = (apps_remote("do=state").get("device") or {}).get("sizeClass") == "regular"
    # S is square on the phone and on the iPad's dashboard grid (its unit grows with the columns there):
    # docs/relay-apps-layout.md §3, infra/relay-browser/relevance/vectors/tile-geometry.json.
    check("1. a widget has no name under it and keeps its shape: S is square" + (" on the iPad's dashboard grid" if wide else ""),
          fa[2] > 0 and abs(fa[3] - fa[2]) <= 1 and (fa[2] >= 150 if not wide else fa[2] >= 161), str(fa))
    ui = axe("describe-ui").stdout
    # No element saying "Smoke Cards" just below a widget's glass (the icon keeps its own name, elsewhere).
    def nodes(tree):
        for n in tree if isinstance(tree, list) else [tree]:
            yield n
            yield from nodes(n.get("children") or [])
    try:
        found = [n for n in nodes(json.loads(ui)) if n.get("AXLabel") == "Smoke Cards"]
    except ValueError:
        found = []
    below = []
    for item, f in t.items():
        if item.startswith(f"widget:{app_id}/"):
            for n in found:
                fr = n.get("frame") or {}
                cx, cy = fr.get("x", 0) + fr.get("width", 0) / 2, fr.get("y", 0) + fr.get("height", 0) / 2
                if f[0] <= cx <= f[0] + f[2] and f[1] + f[3] - 4 <= cy <= f[1] + f[3] + 40:
                    below.append((item, fr))
    check("1. no app name under the widgets; VoiceOver keeps the widget's label", "A, Smoke Cards widget" in ui and not below, str(below)[:200])
    shot("01-tab.png", "the tab: widgets fill their slots (no names under them), icons keep theirs")
    # 2
    m = (apps_remote("do=state").get("manifests") or {}).get(app_id, {})
    check("2. defaults: a widget expands, an icon opens full screen", m.get("openMode") == "expand" and m.get("iconOpenMode") == "fullscreen", str(m))
    # 3
    tap_tile(f"widget:{app_id}/a:s")
    st = wait_for(lambda: card_state() == "open", 6)
    c = card()
    top = apps_remote("do=state").get("top")
    check("3. AXe: a widget tap expands it in place (card open, no app screen)", st and top != "RelayAppScreen", f"{c} top={top}")
    rest = (c.get("card") or {}).get("rest") or [0, 0, 0, 0]
    check("3. the card rests as wide as the grid, above the tab bar", rest[2] >= fa[2] * 2 and rest[3] > 300, str(rest))
    time.sleep(0.6)
    shot("03-card.png", "widget a expanded in place: the card over the dimmed tab")
    probes["open"] = (card().get("probe") or {}).get("open")
    print("  open probe:", probes["open"])
    js = apps_remote("do=js", "app=" + app_id, "code=return [location.hash, window.relay && relay.presentation, document.documentElement.className]")
    # 4
    axe("tap", "-x", 200, "-y", max(80, rest[1] - 60))
    gone = wait_for(lambda: not apps_remote("do=card-state").get("card", {}).get("up"), 6)
    check("4. AXe: a tap on the dim collapses the card into the tile", gone)
    probes["close"] = (card().get("probe") or {}).get("close")
    print("  close probe:", probes["close"])
    time.sleep(0.8)
    shot("04-collapsed.png", "collapsed back into the tile")
    # 5
    tap_tile(f"widget:{app_id}/a:s")
    wait_for(lambda: card_state() == "open", 6)
    rest = (card().get("card") or {}).get("rest") or rest
    axe("swipe", "--start-x", int(rest[0] + rest[2] / 2), "--start-y", int(rest[1] + 20), "--end-x", int(rest[0] + rest[2] / 2), "--end-y", int(rest[1] + rest[3] * 0.8), "--duration", "0.35")
    gone = wait_for(lambda: not apps_remote("do=card-state").get("card", {}).get("up"), 6)
    if not gone:
        apps_remote("do=card-swipe", "fraction=0.6")
        gone = wait_for(lambda: not apps_remote("do=card-state").get("card", {}).get("up"), 6)
        check("5. a swipe down collapses the card (debug remote's swipe; AXe's synthesized swipe did not start the pan)", gone)
    else:
        check("5. AXe: a swipe down on the card collapses it", gone)
    time.sleep(0.8)
    # 6
    tap_tile(f"widget:{app_id}/a:s")
    wait_for(lambda: card_state() == "open", 6)
    time.sleep(0.4)
    tapped = axe_tap_label("Full Screen")
    st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 8)
    time.sleep(0.8)
    check("6. AXe: Full Screen moves the card's app full screen (same page, route #a)", tapped and st and str(st.get("url", "")).endswith("#a"), str((st or {}).get("url")))
    check("6. no card left over the tab", not apps_remote("do=card-state").get("card", {}).get("up"))
    loads = (st or {}).get("loads")
    shot("06-fullscreen.png", "full screen from the card")
    close_app()
    check("6. closing it morphs back into the tile", "close_done" in apps_remote("do=state").get("morph", {}).get("last", {}))
    # 7
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(1.0)
    tap_tile(f"app:{app_id}")
    st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 8)
    check("7. AXe: an icon tap opens the app full screen", bool(st) and not apps_remote("do=card-state").get("card", {}).get("up"))
    close_app()
    # 8
    time.sleep(3.0)
    status, got = api("GET", f"/v1/layout?user_id={a.user}")
    check("8. the bot's GET lists the tiles it can place", status == 200 and any(t.get("widget") == "a" for t in got.get("tiles", [])), str(status))
    body = {"user_id": a.user, "channel_id": a.channel,
            "tiles": [{"tile": "widget", "app": app_id, "widget": "b"}, {"tile": "widget", "app": app_id, "widget": "a", "size": "m"}, {"tile": "browser"}],
            "hidden": [{"tile": "app", "app": app_id}, {"tile": "widget", "app": pulse_id, "widget": "x"}]}
    # Every other tile of this bot (the account's other apps) keeps what the device shows now: shown ones stay shown
    # in their order after ours, the others hidden (tiles + hidden must name them all).
    named = {(t.get("tile"), t.get("app"), t.get("widget")) for t in body["tiles"] + body["hidden"]}
    shown_now = [t for t in ((got.get("devices") or [{}])[0].get("tiles") or []) if t.get("tile") != "browser"]
    for t in shown_now:
        key = (t.get("tile"), t.get("app"), t.get("widget"))
        if key not in named:
            body["tiles"].append({k: t[k] for k in ("tile", "app", "widget", "size") if t.get(k)})
            named.add(key)
    for t in got.get("tiles", []):
        if t.get("tile") != "browser" and (t.get("tile"), t.get("app"), t.get("widget")) not in named:
            body["hidden"].append({k: t[k] for k in ("tile", "app", "widget") if t.get(k)})
            named.add((t.get("tile"), t.get("app"), t.get("widget")))
    rest_tiles = body["tiles"][3:]
    status, res = api("PUT", "/v1/layout", body)
    check("8. PUT /v1/layout: a new revision", status == 200 and (res.get("layout") or {}).get("rev"), f"{status} {res.get('error')} {res.get('detail')}")
    rev = (res.get("layout") or {}).get("rev")
    want = [f"widget:{app_id}/b:s", f"widget:{app_id}/a:m", "browser"]
    lay = wait_for(lambda: (lambda l: l if l[:3] == want else None)(layout()), 12) or layout()
    check("8. the device applied it: its order, M size, the Browser where it was placed", lay[:3] == want, str(lay[:5]))
    check("8. hidden: the icon and the widget-only app's widget are gone", f"app:{app_id}" not in lay and f"widget:{pulse_id}/x:s" not in lay, str(lay))
    st = apps_remote("do=state")
    applied = [x for x in st.get("botLayouts", []) if x.get("rev") == rev]
    check("8. applied once (state botLayouts)", applied and applied[0].get("applied") == rev and st.get("layoutChanged") is False, str(st.get("botLayouts")))
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(1.5)
    shot("08-bot-layout.png", "after the bot's layout: B, A (medium), the Browser; icon hidden")
    time.sleep(3.0)
    status, got = api("GET", f"/v1/layout?user_id={a.user}")
    dev = (got.get("devices") or [{}])[0]
    check("8. the device reported its tab (the bot reads it back)", dev.get("applied_rev") == rev and [f"{t.get('tile')}:{t.get('app', '')}/{t.get('widget', '')}" for t in dev.get("tiles", [])][:2] == [f"widget:{app_id}/b", f"widget:{app_id}/a"], str(dev)[:300])
    # 9
    tapped = False
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(1.0)
    frame = tiles().get(f"widget:{app_id}/a:m")
    if frame:
        axe("touch", "-x", int(frame[0] + frame[2] / 2), "-y", int(frame[1] + 60), "--down", "--up", "--delay", "1.2")
        time.sleep(1.2)
        shot("09-widget-menu.png", "the widget's menu: Tap Opens, Move to Top, Remove Widget, …")
        tapped = axe_tap_label("Move to Top")
        time.sleep(1.5)
    lay = layout()
    check("9. AXe: the person's Move to Top puts A first", tapped and lay[:1] == [f"widget:{app_id}/a:m"], str(lay[:4]))
    apps_remote("do=pull")
    time.sleep(1.0)
    lay = layout()
    st = apps_remote("do=state")
    check("9. it stays through a pull; layoutChanged", lay[:1] == [f"widget:{app_id}/a:m"] and st.get("layoutChanged") is True, str(lay[:3]))
    time.sleep(3.0)
    status, got = api("GET", f"/v1/layout?user_id={a.user}")
    check("9. the bot sees changed_by_person", (got.get("devices") or [{}])[0].get("changed_by_person") is True)
    shot("09-person-moved.png", "the person moved A to the top after the bot's layout")
    # 10
    body["tiles"] = [{"tile": "browser"}, {"tile": "widget", "app": app_id, "widget": "b"}, {"tile": "app", "app": app_id}, {"tile": "widget", "app": app_id, "widget": "a", "size": "s"}] + rest_tiles
    body["hidden"] = [h for h in body["hidden"] if not (h.get("tile") == "app" and h.get("app") == app_id)]
    status, res = api("PUT", "/v1/layout", body)
    want = ["browser", f"widget:{app_id}/b:s", f"app:{app_id}", f"widget:{app_id}/a:s"]
    lay = wait_for(lambda: (lambda l: l if l[:4] == want else None)(layout()), 12) or layout()
    check("10. the bot's next revision wins again", status == 200 and lay[:4] == want, str(lay[:5]))
    # 11
    status, res = api("PATCH", f"/v1/apps/{app_id}", {"open_mode": "fullscreen"})
    ok = wait_for(lambda: ((apps_remote("do=state").get("manifests") or {}).get(app_id, {}).get("openMode") == "fullscreen"), 10)
    check("11. PATCH open_mode fullscreen: the device follows (no new version)", status == 200 and res.get("open_mode") == "fullscreen" and ok, str(status))
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(1.0)
    tap_tile(f"widget:{app_id}/b:s")
    st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 8)
    check("11. AXe: the widget tap now opens full screen", bool(st) and not apps_remote("do=card-state").get("card", {}).get("up"))
    close_app()
    menu = apps_remote("do=widget-menu", "app=" + app_id, "widget=b").get("menu") or []
    check("11. the widget's menu has Tap Opens ▸ Card|Full Screen", any(x.startswith("Tap Opens ▸ Card|Full Screen") for x in menu), str(menu))
    apps_remote("do=open-mode", "app=" + app_id, "value=card")
    m = (apps_remote("do=state").get("manifests") or {}).get(app_id, {})
    check("11. the person's Tap Opens ▸ Card wins on this device", m.get("openMode") == "expand" and m.get("openModeChoice") == "expand", str(m))
    # Change the record's value and let the device see the change (a value changed between two pulls counts).
    status, res = api("PATCH", f"/v1/apps/{app_id}", {"open_mode": "expand"})
    ok = wait_for(lambda: (lambda m: m.get("botOpenMode") == "expand" and not m.get("openModeChoice") and m.get("openMode") == "expand")((apps_remote("do=state").get("manifests") or {}).get(app_id, {})), 10)
    check("11. a changed record value drops the person's choice", ok)
    # 12-16: a screen per device (plugin 0.12.1, docs/relay-apps-layout.md "2b").
    me = apps_remote("do=state").get("device") or {}
    my_id, my_form = me.get("id", ""), me.get("form", "phone")
    other_form = "phone" if my_form == "tablet" else "tablet"
    time.sleep(3.0)
    status, got = api("GET", f"/v1/layout?user_id={a.user}")
    dev = next((d for d in got.get("devices") or [] if d.get("device") == my_id), {})
    check("12. the device reports its form, size class, screen and model", dev.get("form") == my_form and dev.get("size_class") in ("compact", "regular") and (dev.get("screen") or {}).get("w", 0) > 0 and dev.get("model"), str(dev)[:300])
    base_tiles = [{"tile": "widget", "app": app_id, "widget": "b"}, {"tile": "app", "app": app_id}, {"tile": "widget", "app": app_id, "widget": "a", "size": "s"}] + rest_tiles
    before = layout()
    other = dict(body, target=other_form, tiles=[{"tile": "widget", "app": app_id, "widget": "a", "size": "m"}] + [t for t in base_tiles if t.get("widget") != "a"])
    status, res = api("PUT", "/v1/layout", other)
    other_rev = (res.get("layout") or {}).get("rev")
    time.sleep(4.0)
    st = apps_remote("do=state")
    check(f"12. a revision for the other form ({other_form}) is not applied here", status == 200 and layout()[:4] == before[:4] and all(x.get("applied") != other_rev for x in st.get("botLayouts", [])), f"{status} {layout()[:4]}")
    mine = dict(body, target="device:" + my_id, tiles=[{"tile": "app", "app": app_id}, {"tile": "widget", "app": app_id, "widget": "a", "size": "m"}, {"tile": "widget", "app": app_id, "widget": "b"}, {"tile": "browser"}] + rest_tiles)
    status, res = api("PUT", "/v1/layout", mine)
    want = [f"app:{app_id}", f"widget:{app_id}/a:m", f"widget:{app_id}/b:s", "browser"]
    lay = wait_for(lambda: (lambda l: l if l[:4] == want else None)(layout()), 12) or layout()
    check("13. a revision for this device (device:<id>) is applied", status == 200 and (res.get("layout") or {}).get("target") == "device:" + my_id and lay[:4] == want, f"{status} {lay[:4]}")
    status, res = api("PUT", "/v1/layout", {"user_id": a.user, "channel_id": a.channel, "target": "device:" + my_id, "open_modes": {app_id: "fullscreen"}})
    ok = wait_for(lambda: (lambda m: m.get("openMode") == "fullscreen")((apps_remote("do=state").get("manifests") or {}).get(app_id, {})), 12)
    check("14. per-device open_modes without tiles: the widget opens full screen here, the arrangement stays", status == 200 and (res.get("layout") or {}).get("tiles_kept") is True and ok and layout()[:4] == want, f"{status} {layout()[:4]}")
    apps_remote("do=tab-scroll", "y=-1000")
    time.sleep(1.0)
    tap_tile(f"widget:{app_id}/a:m")
    st = wait_for(lambda: (lambda s: s if s.get("top") == "RelayAppScreen" else None)(apps_remote("do=state")), 8)
    check("14. AXe: the widget tap opens full screen", bool(st) and not apps_remote("do=card-state").get("card", {}).get("up"))
    close_app()
    status, res = api("PUT", "/v1/layout", {"user_id": a.user, "channel_id": a.channel, "target": "device:" + my_id, "widgets_first": True, "open_modes": {app_id: "expand"}})
    def widgets_first_now():
        order = [t["item"] for t in apps_remote("do=widgets").get("tiles", [])]
        kinds = ["w" if i.startswith("widget:") else "i" for i in order]
        if not kinds or "i" not in kinds:
            return None
        return order if "w" not in kinds[kinds.index("i"):] else None
    order = wait_for(widgets_first_now, 12)
    check("15. widgets_first: every widget before any icon", status == 200 and bool(order), str([t["item"] for t in apps_remote("do=widgets").get("tiles", [])][:8]))
    shot("15-widgets-first.png", "widgets_first on this device: widgets, then the icons")
    status, res = api("POST", "/v1/layout/generate", {"user_id": a.user, "channel_id": a.channel, "target": "device:" + my_id})
    rev = (res.get("layout") or {}).get("rev")
    ok = wait_for(lambda: any(x.get("applied") == rev and x.get("generated") for x in apps_remote("do=state").get("botLayouts", [])), 12)
    check("16. generate for this device: a generated revision, applied", status == 200 and (res.get("layout") or {}).get("generated") is True and ok, f"{status} {res.get('error')} {res.get('detail')}")
    shot("16-generated.png", "a generated screen for this device")
    # Back to one layout for every device, plain order.
    api("PUT", "/v1/layout", dict(body, tiles=base_tiles, widgets_first=False))
    for victim in (app_id, pulse_id):
        api("DELETE", f"/v1/apps/{victim}")
    gone = wait_for(lambda: not any(app_id in i or pulse_id in i for i in layout()), 10)
    check("11. delete: no tile of either app left", gone)
    json.dump({"mode": "layout", "checks": [{"check": l, "ok": ok} for l, ok in checks], "shots": shots, "probes": probes},
              open(os.path.join(out, "index.json"), "w"), indent=1, ensure_ascii=False)
    print("index:", os.path.join(out, "index.json"))
    return checks


def tg_widgets_cases(a, base, token, step, log):
    """--tg-widgets: Telegram-format widgets in chat (docs/relay-telegram-widgets.md), no model. A dedicated bot
    (--tg-bot-token-file or $RELAY_TGW_BOT_TOKEN_FILE: a second bot, not one a Hermes worker serves) posts widgets into its DM with the person and plays its own worker
    (GET /v2/app-calls/next with its token), so every answer is deterministic; the device is driven by the debug remote
    (tgwidget do=…) and AXe.
      1. the in-app corpus boot: every widget of widget-sandbox's corpus/showcase and corpus/bot-demos booted on this
         build (iOS, QuickJS): errors and heights
      2. the bot posts the poll (bot-demos/02-poll) with an ask handler: it renders in the DM (live, its height)
      3. a state edit (POST /v2/widgets/{post}/data) reaches the running widget: the applied update_at moves, the
         widget's view is the same (no restart), the post keeps edit_at 0
      4. an AXe tap on an option: the bot's worker gets widget_query vote:N with the state and the asker (tg_id equal
         to the device's viewer id), writes the state with if_update_at, answers JSON; the widget shows it
      5. a query claimed and never answered ends TIMEOUT (15 s) and the next tap is not BUSY
      6. refusals: a widget whose post has no declared handler (props written by plain REST) renders but its tap is
         403 no_handler (the widget gets FAILED); a person's post with relay_widget shows only its caption
      7. widget_report: the phone's report (running, height) for the posted widget
      8. the kill switch: WidgetsEnabled off → after a WebSocket hello the bubble shows only its caption; back on
      9. two state edits while Relay is not running: after the relaunch the widget shows the newest (update_at)
     10. gestures: a vertical drag that starts on a widget scrolls the chat; a long press opens the message's menu"""
    import re
    checks = []

    def check(label, ok, detail=""):
        checks.append((label, bool(ok)))
        print(("PASS " if ok else "FAIL ") + label + (f" ({detail})" if detail else ""))

    if not a.tg_bot_token_file or not a.person_session_file:
        sys.exit("--tg-widgets needs --tg-bot-token-file (or $RELAY_TGW_BOT_TOKEN_FILE) and --person-session-file "
                 "(or $RELAY_PERSON_SESSION_FILE)")
    bot_token = open(os.path.expanduser(a.tg_bot_token_file)).read().strip()
    _, me = http(base, bot_token, "GET", "/api/v4/users/me")
    bot_id = me.get("id")
    status, dm = http(base, bot_token, "POST", "/api/v4/channels/direct", [bot_id, a.user])
    channel = dm.get("id")
    print("bot", me.get("username"), bot_id, "DM", channel, status)
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    corpus = os.path.join(root, "third-party", "widget-sandbox", "corpus")
    poll_html = open(os.path.join(corpus, "bot-demos", "02-poll.html")).read()
    worker = "tgsmoke-" + uuid.uuid4().hex[:12]

    def tg(*args, timeout="60"):
        out = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-remote.py"),
                              a.udid, "tgwidget"] + list(args), capture_output=True, text=True,
                             env=dict(os.environ, RELAY_REMOTE_TIMEOUT=timeout))
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"error": out.stderr.strip() or out.stdout.strip()}
        extra = result.get("extra", {})
        if not result.get("ok"):
            extra["error"] = result.get("error")
        return extra

    def raw_remote(*args):
        subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-remote.py"),
                        a.udid] + list(args), capture_output=True, text=True)

    def widget(post_id):
        for _ in range(20):
            for w in tg("do=state").get("widgets", []):
                if w.get("post_id") == post_id:
                    return w
            time.sleep(0.5)
        return {}

    def shot(name):
        screenshot(a.udid, os.path.join(a.out, "tg-" + name + ".png"))

    def axe(*args):
        subprocess.run([a.axe, *args, "--udid", a.udid], capture_output=True)

    def post_widget(html, caption, public=None, chat=None, queries=None):
        body = {"channel_id": channel, "message": caption, "html": html}
        if public is not None:
            body["public_data"] = public
        if chat is not None:
            body["chat_data"] = chat
        if queries:
            body["allow_queries"] = True
            body["queries"] = queries
        return http(base, bot_token, "POST", PLUGIN + "/v2/widgets", body)

    def set_data(post_id, **fields):
        return http(base, bot_token, "POST", PLUGIN + f"/v2/widgets/{post_id}/data", fields)

    def next_calls(wait=15):
        status, out = http(base, bot_token, "GET", PLUGIN + f"/v2/app-calls/next?wait={wait}&max=4&worker={worker}", timeout=wait + 10)
        return [c for c in (out.get("calls") or []) if c.get("kind") == "widget_query"] if status == 200 else []

    def answer(call_id, result):
        return http(base, bot_token, "POST", PLUGIN + f"/v2/app-calls/{call_id}/result?worker={worker}", {"result": result})

    def open_dm():
        raw_remote("chat", "query=dm:" + me.get("username", "tgw-smoke"))
        time.sleep(2.0)

    def tap_poll_option(index, w):
        # The poll's rows: the widget's frame in the bubble is not in window points, so tap by the widget's own
        # layout: the first row starts ~72 pt below the widget's top, rows ~52 pt apart (02-poll.html's CSS).
        frame = w.get("window_frame") or []
        if len(frame) != 4:
            return False
        x = frame[0] + 120
        y = frame[1] + 92 + index * 52
        axe("tap", "-x", str(int(x)), "-y", str(int(y)))
        return True

    # 1. The corpus on this build (the remote answers once the app is up).
    for _ in range(10):
        if "widgets" in tg("do=state"):
            break
        time.sleep(2.0)
    for sub in ("bot-demos", "showcase"):
        res = tg("do=corpus", "dir=" + os.path.join(corpus, sub), "width=360", timeout="300")
        rows = res.get("results") or []
        if not rows:
            print("  corpus answer:", json.dumps(res)[:400])
        bad = [r for r in rows if not r.get("ok")]
        log.append({"case": "corpus " + sub, "result": res})
        check(f"1 corpus {sub}: {len(rows) - len(bad)}/{len(rows)} boot with a height", rows and len(bad) <= max(1, len(rows) // 20),
              ", ".join(f"{r['file']}: {r.get('error') or r.get('stopped') or 'no height'}" for r in bad[:5]))

    # Drain stale calls of this bot.
    next_calls(wait=0)

    # 2. The poll.
    poll_state = {"q": "Lunch today?", "o": ["Pizza", "Sushi", "Salad"], "v": [2, 1, 0], "r": 1}
    status, posted = post_widget(poll_html, "Lunch poll (smoke)", public=json.dumps(poll_state, separators=(",", ":")),
                                 queries={"mode": "ask", "instructions": "smoke: answered by the smoke script", "accept": "^vote:[0-5]$"})
    post_id = posted.get("post_id")
    check("2 the bot posted the poll widget", status == 201 and post_id, f"{status} {posted.get('error', '')}")
    open_dm()
    w = widget(post_id)
    check("2 it renders in the DM (live, a height)", w.get("live") and (w.get("reported_height") or 0) >= 50, json.dumps(w)[:300])
    shot("2-poll")
    view_id = w.get("view_id")

    # 3. A state edit.
    poll_state.update(v=[2, 1, 4], r=2)
    status, edited = set_data(post_id, public_data=json.dumps(poll_state, separators=(",", ":")))
    time.sleep(2.0)
    w = widget(post_id)
    check("3 the edit reached the running widget (update_at)", status == 200 and w.get("update_at") == edited.get("update_at"),
          f"{w.get('update_at')} vs {edited.get('update_at')}")
    check("3 the same widget, not restarted (view id)", w.get("view_id") == view_id and view_id, f"{view_id} → {w.get('view_id')}")
    _, p = http(base, bot_token, "GET", f"/api/v4/posts/{post_id}")
    check("3 the post is not marked edited", p.get("edit_at") == 0)
    shot("3-poll-edited")

    # 4. A tap, answered by this script as the bot's worker.
    if a.axe and tap_poll_option(1, w):
        calls = []
        for _ in range(3):
            calls = next_calls(wait=10)
            if calls:
                break
        call = calls[0] if calls else {}
        req = call.get("request") or call
        check("4 the tap reached the bot as widget_query vote:1", req.get("data") == "vote:1", json.dumps(call)[:300])
        frm = req.get("from") or {}
        check("4 the asker is the person, with only id, tg_id and username", frm.get("id") == a.user and set(frm) <= {"id", "tg_id", "username"})
        if call:
            poll_state.update(v=[2, 2, 4], r=3)
            s, wr = set_data(post_id, public_data=json.dumps(poll_state, separators=(",", ":")), if_update_at=(req.get("widget") or {}).get("update_at"))
            check("4 the state written with if_update_at", s == 200, f"{s} {wr}")
            s, _ = answer(call["id"], json.dumps({"my": 1, "v": poll_state["v"], "r": 3}, separators=(",", ":")))
            time.sleep(2.5)
            w = widget(post_id)
            bridge = w.get("bridge") or []
            check("4 the widget got the answer", "request:vote:1" in bridge and any(e.startswith("answer:answered(Optional(") for e in bridge), str(bridge[-4:]))
            shot("4-poll-voted")

        # 5. Claimed and never answered: TIMEOUT, then the next tap goes out.
        tap_poll_option(2, w)
        calls = next_calls(wait=10)
        started = time.time()
        if calls:
            deadline = time.time() + 25
            while time.time() < deadline:
                bridge = widget(post_id).get("bridge") or []
                if bridge and bridge[-1] == "answer:timeout":
                    break
                time.sleep(1.0)
            check("5 a query never answered ends TIMEOUT within ~15 s", (widget(post_id).get("bridge") or [""])[-1] == "answer:timeout", f"{time.time() - started:.1f}s")
            tap_poll_option(0, widget(post_id))
            calls2 = next_calls(wait=10)
            check("5 the next tap is not BUSY: it reaches the bot", bool(calls2))
            for c in calls2:
                answer(c["id"], None)
        else:
            check("5 the second tap reached the bot", False)
    else:
        check("4 taps need --axe and the widget's window frame", False)

    # 6. Refusals.
    s, plain = http(base, bot_token, "POST", "/api/v4/posts", {"channel_id": channel, "message": "no handler (smoke)",
                    "props": {"relay_widget": {"v": 1, "html": poll_html, "public_data": json.dumps(poll_state), "allow_queries": True}}})
    plain_id = plain.get("id")
    time.sleep(2.0)
    open_dm()
    w2 = widget(plain_id)
    check("6 a widget posted by plain REST renders", w2.get("live"), json.dumps(w2)[:200])
    if a.axe and tap_poll_option(0, w2):
        time.sleep(3.0)
        bridge = widget(plain_id).get("bridge") or []
        check("6 its tap is refused (no handler): the widget gets FAILED", bridge[-1:] == ["answer:failed"], str(bridge[-3:]))
    carol_session = os.path.expanduser(a.person_session_file)
    if os.path.exists(carol_session):
        ct = open(carol_session).read().strip()
        s, pp = http(base, ct, "POST", "/api/v4/posts", {"channel_id": channel, "message": "a person's widget (smoke)",
                     "props": {"relay_widget": {"v": 1, "html": "<p>person</p>"}}})
        time.sleep(2.0)
        check("6 a person's post with relay_widget is not drawn as a widget", s == 201 and not widget(pp.get("id")), pp.get("id"))
    shot("6-refusals")

    # 7. widget_report: only the posting bot, only once the person allowed it on this device.
    remote(a.udid, "forget")
    r = command(base, bot_token, a.user, channel, "widget_report", {"post_id": post_id, "wait_ms": 600}, 30)
    check("7 widget_report from a bot the person never allowed: not_allowed", r.get("error") == "not_allowed", r.get("error"))
    # The person allows the test bot for this browser session (Allow on its open), as they would.
    opener = threading.Thread(target=lambda: command(base, bot_token, a.user, channel, "open", {"url": a.page}, 60))
    opener.start()
    for _ in range(60):
        if remote(a.udid, "state").get("consentVisible") and not remote(a.udid, "allow").get("error"):
            break
        time.sleep(0.5)
    opener.join(70)
    r = command(base, bot_token, a.user, channel, "widget_report", {"post_id": post_id, "wait_ms": 600}, 30)
    report_w = (r.get("widget") or (r.get("extra") or {}).get("widget") or {})
    check("7 widget_report: running, with a height", r.get("ok") and report_w.get("running") and (report_w.get("height") or 0) > 0, (r.get("outcome") or r.get("error") or "")[:200])
    shown = report_w.get("on_screen") or {}
    log.append({"case": "widget_report", "result": r})
    # The other bot (--channel's: its own DM with the person) asks for this post's report: the device refuses it.
    r2 = command(base, token, a.user, a.channel, "widget_report", {"post_id": post_id, "wait_ms": 300}, 30)
    check("7 another bot's report on this widget is refused (not_author or not_allowed)", r2.get("error") in ("not_author", "not_allowed"), r2.get("error"))
    command(base, bot_token, a.user, channel, "close", {}, 30)

    # 8. The kill switch.
    def plugin_setting(value):
        # mmctl's config set cannot add a plugin key that was never saved: a patch can.
        patch = os.path.join(a.out, "tg-widgets-setting.json")
        json.dump({"PluginSettings": {"Plugins": {"org.relaychat.browser": {"widgetsenabled": value == "true"}}}}, open(patch, "w"))
        subprocess.run(["docker", "cp", patch, "mmdev-mattermost-1:/tmp/tg-widgets-setting.json"], capture_output=True)
        subprocess.run(["docker", "exec", "mmdev-mattermost-1", "mmctl", "--local", "config", "patch", "/tmp/tg-widgets-setting.json"], capture_output=True)
    def relaunch():
        subprocess.run(["xcrun", "simctl", "terminate", a.udid, "org.relaychat.Relay"], capture_output=True)
        subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
        time.sleep(8.0)
        for _ in range(10):
            if "widgets" in tg("do=state"):
                break
            time.sleep(2.0)
    # The device reads the setting at launch, on a WebSocket hello and on every return to the foreground.
    plugin_setting("false")
    try:
        time.sleep(1.0)
        relaunch()
        open_dm()
        w = next((x for x in tg("do=state").get("widgets", []) if x.get("post_id") == post_id), {})
        killed = tg("do=state").get("kill_switch")
        check("8 widgets_enabled off: the kill switch is engaged and the widget is gone", killed is True and not w.get("live"), json.dumps(w)[:200])
        shot("8-kill-switch")
    finally:
        plugin_setting("true")  # never leave the server's widgets off, whatever failed above
    relaunch()
    open_dm()
    check("8 back on", tg("do=state").get("kill_switch") is False and widget(post_id).get("live"))

    # 8b. Widget bots: a list without the test bot hides its widget; the list restored (empty) shows it again.
    def widget_bots(value):
        patch = os.path.join(a.out, "tg-widgets-bots.json")
        json.dump({"PluginSettings": {"Plugins": {"org.relaychat.browser": {"widgetbots": value}}}}, open(patch, "w"))
        subprocess.run(["docker", "cp", patch, "mmdev-mattermost-1:/tmp/tg-widgets-bots.json"], capture_output=True)
        subprocess.run(["docker", "exec", "mmdev-mattermost-1", "mmctl", "--local", "config", "patch", "/tmp/tg-widgets-bots.json"], capture_output=True)
    widget_bots("someone-else-bot")
    try:
        relaunch()
        open_dm()
        st = tg("do=state")
        check("8b widget_bots without this bot: its widget is not drawn", st.get("widget_bots") == [] and not widget(post_id).get("live"), json.dumps(st.get("widget_bots")))
    finally:
        widget_bots("")
    relaunch()
    open_dm()
    check("8b widget_bots cleared: drawn again", tg("do=state").get("widget_bots") is None and widget(post_id).get("live"))

    # 10. Gestures over a widget: a vertical drag that starts on it scrolls the chat; a long press outside its
    # controls opens the message's menu (screenshot); a sideways swipe (swipe-to-reply, screenshot).
    if a.axe:
        open_dm()
        w = widget(post_id)
        frame = w.get("window_frame") or []
        if len(frame) == 4:
            x, y = int(frame[0] + frame[2] / 2), int(frame[1] + 40)
            axe("swipe", "--start-x", str(x), "--start-y", str(y), "--end-x", str(x), "--end-y", str(y + 220), "--duration", "0.4")
            time.sleep(1.5)
            after = widget(post_id).get("window_frame") or []
            check("10 a vertical drag that starts on the widget scrolls the chat", len(after) == 4 and abs(after[1] - frame[1]) > 40, f"{frame[1]:.0f} → {after[1] if after else None}")
            shot("10-scrolled")
            axe("swipe", "--start-x", str(x), "--start-y", str(y + 220), "--end-x", str(x), "--end-y", str(y), "--duration", "0.4")
            time.sleep(1.5)
            frame = widget(post_id).get("window_frame") or frame
            axe("touch", "-x", str(int(frame[0] + 30)), "-y", str(int(frame[1] + 20)), "--down", "--up", "--delay", "1.2")
            time.sleep(1.5)
            shot("10-long-press-menu")
            axe("key", "41")  # escape: close the menu
            time.sleep(1.0)
            raw_remote("chat", "query=dm:" + me.get("username", "tgw-smoke"))
            time.sleep(1.5)
        else:
            check("10 the widget's window frame", False)

    # 9. Edits while Relay is not running.
    subprocess.run(["xcrun", "simctl", "terminate", a.udid, "org.relaychat.Relay"], capture_output=True)
    poll_state.update(v=[3, 2, 4], r=4)
    set_data(post_id, public_data=json.dumps(poll_state, separators=(",", ":")))
    poll_state.update(v=[3, 2, 5], r=5)
    _, last = set_data(post_id, public_data=json.dumps(poll_state, separators=(",", ":")))
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
    time.sleep(8.0)
    open_dm()
    w = widget(post_id)
    check("9 after a relaunch the widget has the newest state", w.get("update_at") == last.get("update_at"), f"{w.get('update_at')} vs {last.get('update_at')}")
    shot("9-relaunch")
    report(a, log, checks, "tg-widgets")



def offscreen_cases(a, base, token, step, log):
    """--offscreen (docs/relay-agent-offscreen.md): the agent's page runs offscreen while the person keeps using Relay.
    Real AXe touches and screenshots; the debug remote reads the state and sets the test-only knobs (reset at the end).
      1. the permission card over the chat: the person types in the composer while it is up, then taps Allow (AXe)
      2. while the bot types and clicks, the person scrolls the chat and sends a message; the chat stays on top;
         with her composer focused and the keyboard up, the bot clicks and types in a page input: her keys stay in
         her composer
      3. screenshot and snapshot offscreen: full size (the picture has the stage viewport's aspect) and right
      4. the chip's tap shows the same page (no reload: window.__relayLoadId kept, rAF at full rate staged and
         watched); the person's swipe-down sends it back and the bot goes on (wait, click)
      5. the code card (Review → the code sheet → Run Once), when the server allows 127.0.0.1:8893 for eval
      6. hand-over with message and index while in the chat: attention (glow, haptic), the notification when Relay is
         in the background, the request card on the page, Done gives the page back
      7. keep-awake: held during a run, released after the gap, on Stop, on Don't Allow, after a relaunch
      8. backgrounded mid-command (the simulator's stand-in for a lock): the queue stays consistent
      9. close: the chip goes"""
    out = a.shots or a.out
    os.makedirs(out, exist_ok=True)
    tools = os.path.dirname(os.path.abspath(__file__))
    checks, shots = [], []

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": detail})
        print(("PASS " if ok else "FAIL ") + name + (f" — {detail}" if detail else ""))
        return ok

    def raw(*args):
        r = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid] + list(args), capture_output=True, text=True)
        try:
            return json.loads(r.stdout)
        except ValueError:
            return {"ok": False, "error": (r.stderr or r.stdout).strip()[:200]}

    def js(code):
        return (raw("agent-browser", "do=js", "which=agent", "code=" + code).get("extra") or {}).get("js")

    def axe(*args):
        return subprocess.run([a.axe, *[str(x) for x in args], "--udid", a.udid], capture_output=True, text=True)

    def shot(name, note=""):
        path = os.path.join(out, name)
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", path], capture_output=True)
        shots.append({"file": name, "note": note})
        print("  screenshot:", path)

    def tap_composer():
        # The chat's composer: "Message" in a chat with a person, "Start …" in a new chat with a bot.
        for label in ("Message", "Start "):
            if subprocess.run([sys.executable, os.path.join(tools, "relay-axe.py"), a.udid, "tap", label] + (["--exact"] if label == "Message" else []),
                              capture_output=True).returncode == 0:
                return True
        # The composer's text view has no label of its own: its place above the home indicator (as the campaign).
        axe("tap", "-x", 200, "-y", 826)
        time.sleep(0.5)
        return True

    def on_screen(text):
        # Any element's whole label or value (a composer's text is its value), case-insensitive (the composer
        # capitalizes the first word).
        out = subprocess.run([a.axe, "describe-ui", "--udid", a.udid], capture_output=True, text=True).stdout
        found = []

        def walk(n):
            for key in ("AXLabel", "AXValue"):
                if text.lower() in str(n.get(key) or "").lower():
                    found.append(n)
            for c in n.get("children", []):
                walk(c)
        for n in json.loads(out or "[]"):
            walk(n)
        return bool(found)

    def send_composer():
        if subprocess.run([sys.executable, os.path.join(tools, "relay-axe.py"), a.udid, "tap", "Send", "--exact"], capture_output=True).returncode != 0:
            axe("tap", "-x", 353, "-y", 826)
        time.sleep(1.0)

    def wait_state(pred, timeout=15.0):
        end = time.time() + timeout
        s = {}
        while time.time() < end:
            s = remote(a.udid, "state")
            if pred(s):
                return s
            time.sleep(0.5)
        return s

    def find(observation, needle):
        for line in (observation or "").splitlines():
            line = line.lstrip("*")
            if line.startswith("[") and needle.lower() in line.lower():
                return int(line[1:line.index("]")])
        return None

    def posts_since(since):
        _, posts = http(base, token, "GET", f"/api/v4/channels/{a.channel}/posts?since={since}")
        return [p for p in (posts.get("posts") or {}).values() if p.get("user_id") == a.user]

    raw("agent-browser", "do=frames", "on=1")
    raw("agent-browser", "do=offscreen", "on=1")
    step("close", {})
    raw("agent-browser", "do=forget")
    # carol is in another chat (not the bot's DM: a post there would start a turn of the bot's model).
    raw("chat", "query=" + a.other_chat)
    # After a fresh launch the chat list's navigation takes a moment.
    wait_state(lambda s: s.get("top") == "ChatControllerImpl", 15)
    time.sleep(1.0)

    # 1. The permission card over the chat; the composer keeps working while it is up.
    opening = background(lambda: step("open", {"url": a.page}, timeout=120))
    s = wait_state(lambda s: s.get("consentVisible"), 20)
    check("1. the permission card shows while the chat stays on top", s.get("consentVisible") and s.get("top") == "ChatControllerImpl"
          and s.get("browsersOnStack", 0) == 0, s.get("consentPrompt", "")[:120])
    tap_composer()
    time.sleep(0.8)
    axe("type", "typing while the agent asks")
    shot("01-consent-card-over-chat.png", "the permission card over carol's DM while she types in the composer")
    check("   the composer took the typing under the card", on_screen("typing while the agent asks"))
    consent_answer(a.udid, "allow")
    r = opening.join(120)
    check("   Allow (the alert's answer): open answers, offscreen", r.get("ok"), r.get("outcome", ""))
    s = remote(a.udid, "state")
    check("   no browser presented: the chat is on top, the page is on the stage, the chip shows",
          s.get("top") == "ChatControllerImpl" and s.get("browsersOnStack", 0) == 0 and s.get("stage") == "offscreen" and s.get("chipVisible"),
          f"top {s.get('top')} stage {s.get('stage')} chip {s.get('chipVisible')} stageUnderRoot {s.get('stageUnderRoot')}")
    check("   the stage is in the window, under the root", s.get("stageInWindow") and s.get("stageUnderRoot"))
    check("   keep-awake held during the run", (s.get("keepAwake") or {}).get("held") and s.get("idleTimerDisabled"))
    shot("02-chip-over-chat.png", "the chip over the DM after open")
    # Sent (to dave), so the composer is empty for the next part.
    send_composer()

    # 2. The bot types and clicks while the person scrolls the chat and sends a message.
    q = find(r.get("observation"), "search products")
    since = int(time.time() * 1000)

    def agent_work():
        r1 = step("type", {"index": q, "text": "mug", "submit": True})
        add = find(r1.get("observation"), "add to cart")
        r2 = step("click", {"index": add}) if add is not None else {"ok": False}
        return r1, r2
    working = background(agent_work)
    axe("swipe", "--start-x", 200, "--start-y", 300, "--end-x", 200, "--end-y", 600, "--duration", 0.3)
    axe("swipe", "--start-x", 200, "--start-y", 600, "--end-x", 200, "--end-y", 300, "--duration", 0.3)
    tap_composer()
    time.sleep(0.6)
    axe("type", "sent while the agent works")
    time.sleep(0.4)
    send_composer()
    r1, r2 = working.join(120)
    time.sleep(2.0)
    mine = ["sent while the agent works"] if on_screen("sent while the agent works") else []
    s = remote(a.udid, "state")
    check("2. the bot typed and clicked offscreen", r1.get("ok") and r2.get("ok"), f"{r1.get('outcome')} / {r2.get('outcome')}")
    check("   carol's message went out meanwhile", "sent while the agent works" in mine, str(mine)[:120])
    check("   the chat stayed on top", s.get("top") == "ChatControllerImpl" and s.get("stage") == "offscreen")
    shot("03-chat-while-agent-works.png", "carol's message sent while the bot typed and clicked offscreen")

    # 2b. The agent's real actions on a page input while carol's composer has the focus and the keyboard: the page must
    # not take the first responder (Android's focusable offscreen WebView did, and her keys went into the hidden page).
    tap_composer()
    time.sleep(0.8)
    axe("type", "before ")
    snap = step("snapshot", {})
    email = find(snap.get("observation"), "email")
    r1 = step("click", {"index": email}) if email is not None else {"ok": False}
    r2 = step("type", {"index": email, "text": "agent@example.com"}) if email is not None else {"ok": False}
    time.sleep(0.5)
    axe("type", "after")
    time.sleep(0.8)
    composer = "before after" if on_screen("before after") else ""
    s = remote(a.udid, "state")
    print("  focus guard:", s.get("focusRestored"), [e for e in s.get("events", []) if e.startswith("focus:")][-2:])
    page_value = js("const e = [...document.querySelectorAll('input')].find(i => /email/i.test(i.placeholder || i.name || i.type)); return e ? e.value : ''") or ""
    shot("03b-composer-kept-while-agent-types.png", "carol's composer keeps the focus and her typing while the agent clicks and types in a page input")
    check("2b. the agent clicks and types in a page input offscreen", r1.get("ok") and r2.get("ok"), f"{r1.get('outcome')} / {r2.get('outcome')}")
    check("   carol's keys stay in her composer (the page never took the first responder)", "before after" in composer and "after" not in page_value
          and "before" not in page_value, f"page input value {page_value!r}")
    check("   the page input has only the agent's text", page_value == "agent@example.com", repr(page_value))
    send_composer()

    # 3. Screenshot and snapshot offscreen: full size and right.
    r = step("screenshot", {})
    path = r.get("image_saved")
    size = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", path or "/dev/null"], capture_output=True, text=True).stdout.split()
    vp = js("return JSON.stringify([innerWidth, innerHeight, visualViewport.width, visualViewport.height, document.visibilityState])") or "[]"
    try:
        vp = json.loads(vp)
        w, h = int(size[-3]), int(size[-1])
        aspect_ok = abs((w / h) - (vp[0] / vp[1])) < 0.03
    except Exception:
        aspect_ok, w, h = False, 0, 0
    check("3. screenshot offscreen: the whole viewport, visible to WebKit", r.get("ok") and aspect_ok and vp and vp[4] == "visible",
          f"{w}x{h} px for a {vp} viewport")
    r = step("snapshot", {"full": True})
    check("   snapshot offscreen is the page, with the bot's click in it", "Test Shop" in (r.get("observation") or "") and "Cart: empty" not in (r.get("observation") or ""),
          visible_text(r.get("observation"))[:120])

    # 4. Watch (a real tap on the chip): the same page; the person's swipe-down sends it back.
    js("window.__relayLoadId = window.__relayLoadId || String(Math.random()); return window.__relayLoadId")
    load_id = js("return window.__relayLoadId")
    raf_code = "return await new Promise(r => { let n = 0; const t0 = performance.now(); (function f() { n++; if (performance.now() - t0 < 1000) requestAnimationFrame(f); else r(String(n)); })(); })"
    raf_staged = js(raf_code)
    axe("tap", "--id", "relay-agent-chip")
    s = wait_state(lambda s: s.get("stage") == "watched" and s.get("top") == "BrowserScreen", 10)
    time.sleep(1.0)
    raf_watched = js(raf_code)
    check("4. the chip's tap shows the page", s.get("stage") == "watched" and s.get("top") == "BrowserScreen", f"top {s.get('top')}")
    check("   the same page: no reload", load_id and js("return window.__relayLoadId") == load_id, f"loadId {load_id}")
    check("   rAF at full rate staged and watched", int(raf_staged or 0) > 45 and int(raf_watched or 0) > 45, f"staged {raf_staged}/s, watched {raf_watched}/s")
    shot("04-watching.png", "the watched page with the bar (⌄ to hide)")
    swipes = 0
    # A page scrolled down shows the browser's header collapsed, and a swipe on it scrolls the page: the person
    # scrolls back to the top first (the header expands), then swipes the sheet down from the header.
    for _ in range(2):
        axe("swipe", "--start-x", 200, "--start-y", 300, "--end-x", 200, "--end-y", 800, "--duration", 0.3)
        time.sleep(0.8)
    for start_x, start_y in ((110, 104), (200, 70)):
        # The person's swipe down on the browser sheet, from its header beside the address (a swipe on a page
        # scrolled down only scrolls the page back up); once more elsewhere if the first did not take.
        swipes += 1
        axe("swipe", "--start-x", start_x, "--start-y", start_y, "--end-x", start_x, "--end-y", 780, "--duration", 0.4)
        s = wait_state(lambda s: s.get("stage") == "offscreen" and s.get("top") == "ChatControllerImpl", 6)
        if s.get("stage") == "offscreen":
            break
    check("   the person's swipe-down sends it back offscreen (not to the minimized bar)",
          s.get("stage") == "offscreen" and s.get("browsersMinimized", 0) == 0 and s.get("chipVisible"), f"stage {s.get('stage')} minimized {s.get('browsersMinimized')} swipes {swipes}")
    if s.get("stage") != "offscreen":
        # The bar's ⌄ does the same (and gets the run on).
        axe("tap", "--id", "relay-agent-browser-minimize")
        s = wait_state(lambda s: s.get("stage") == "offscreen", 6)
        check("   the bar's ⌄ sends it back offscreen", s.get("stage") == "offscreen")
    raf_back = js(raf_code)
    r = step("wait", {"seconds": 2})
    r2 = step("snapshot", {})
    check("   the bot goes on offscreen, same page", r.get("ok") and r2.get("ok") and js("return window.__relayLoadId") == load_id,
          f"rAF back on the stage {raf_back}/s")
    shot("05-back-offscreen.png", "after the swipe-down: the chat, the chip")

    # 5. The code card.
    r = background(lambda: step("eval", {"code": "return document.title", "purpose": "read the page title"}, timeout=90))
    s = wait_state(lambda s: s.get("evalPromptVisible") or not s.get("running"), 20)
    if s.get("evalPromptVisible"):
        shot("06-code-card.png", "the code card over the chat")
        check("5. the code card shows over the chat (no sheet until Review)", s.get("top") == "ChatControllerImpl", s.get("evalPrompt", "")[:120])
        axe("tap", "--id", "relay-agent-card-eval-review")
        time.sleep(1.5)
        shot("07-code-sheet-after-review.png", "the code sheet after the person tapped Review")
        axe("tap", "--id", "relay-agent-eval-once")
        res = r.join(60) or {}
        check("   Review → Run Once runs it", res.get("ok") and res.get("approval") == "once", str(res.get("value"))[:60])
    else:
        res = r.join(60) or {}
        check("5. (skipped: the server does not allow eval on 127.0.0.1:8893)", True, res.get("error") or "")

    # 6. Hand-over while the person is in the chat.
    r = step("snapshot", {})
    email = find(r.get("observation"), "email")
    r = step("hand_over", {"reason": "sign-in", "message": "Please sign in to the Test Shop with your email. I'll continue once you're in.", "index": email})
    s = wait_state(lambda s: s.get("attention"), 5)
    check("6. hand-over: the chip asks for attention over the chat", s.get("attention") and "Needs you" in (s.get("presence") or "")
          and s.get("top") == "ChatControllerImpl", (s.get("presence") or "")[:140])
    check("   one haptic", sum("haptic" in e for e in s.get("events", [])) >= 1)
    check("   keep-awake released while the person is asked", not (s.get("keepAwake") or {}).get("held"))
    shot("08-attention-over-chat.png", "the attention state: the chip's ring and the edge glow over the DM")
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "com.apple.Preferences"], capture_output=True)
    time.sleep(3.0)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
    time.sleep(3.0)
    s = remote(a.udid, "state")
    notes = raw("notifications").get("extra") or {}
    posted = [n for n in s.get("notifications", []) if "needs you" in n]
    check("   in the background: the notification with the bot's message", bool(posted), (posted or [""])[-1][:140])
    print("  delivered notifications:", json.dumps(notes)[:300])
    axe("tap", "--id", "relay-agent-chip")
    s = wait_state(lambda s: s.get("requestCard"), 10)
    check("   the chip's tap shows the page with the request card in the bot's words",
          "Please sign in to the Test Shop" in (s.get("requestCard") or "") and s.get("stage") == "watched", s.get("requestCard", "")[:140])
    time.sleep(1.0)
    shot("09-request-card.png", "the request card on the page, the email field ringed")
    axe("tap", "--id", "relay-agent-request-done")
    time.sleep(1.5)
    r = step("snapshot", {})
    check("   Done gives the page back; the next result says so", r.get("ok") and "tapped Done" in (r.get("outcome") or ""))
    axe("tap", "--id", "relay-agent-browser-minimize")
    wait_state(lambda s: s.get("stage") == "offscreen", 8)

    # 7. Keep-awake: the gap, Stop, Don't Allow, a relaunch.
    raw("agent-browser", "do=keep-awake-gap", "s=4")
    step("snapshot", {})
    s1 = remote(a.udid, "state")
    time.sleep(6.0)
    s2 = remote(a.udid, "state")
    check("7. keep-awake: held after a command, released after the gap", (s1.get("keepAwake") or {}).get("held") and not (s2.get("keepAwake") or {}).get("held")
          and not s2.get("idleTimerDisabled"), json.dumps((s2.get("keepAwake") or {}).get("log", [])[-3:]))
    raw("agent-browser", "do=keep-awake-gap", "s=180")
    step("snapshot", {})
    raw("agent-browser", "do=stop")
    s = remote(a.udid, "state")
    check("   released on Stop (and the staged page closed)", not (s.get("keepAwake") or {}).get("held") and not s.get("idleTimerDisabled")
          and s.get("stage") == "none")
    denied = background(lambda: step("open", {"url": a.page}, timeout=60))
    wait_state(lambda s: s.get("consentVisible"), 15)
    consent_answer(a.udid, "deny")
    res = denied.join(60)
    s = remote(a.udid, "state")
    check("   Cancel (the alert's answer) answers denied and holds nothing", res.get("error") == "denied" and not (s.get("keepAwake") or {}).get("held"))
    opened = background(lambda: step("open", {"url": a.page}, timeout=60))
    wait_state(lambda s: s.get("consentVisible"), 15)
    consent_answer(a.udid, "allow")
    opened.join(60)
    running = background(lambda: step("wait", {"seconds": 10}, timeout=60))
    time.sleep(2.0)
    held_before = (remote(a.udid, "state").get("keepAwake") or {}).get("held")
    subprocess.run(["xcrun", "simctl", "terminate", a.udid, "org.relaychat.Relay"], capture_output=True)
    time.sleep(1.0)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
    res = running.join(60)
    time.sleep(4.0)
    raw("agent-browser", "do=frames", "on=1")
    s = remote(a.udid, "state")
    check("   a relaunch mid-command: answered app_restarted, nothing held after", held_before and res.get("error") == "app_restarted"
          and not (s.get("keepAwake") or {}).get("held") and not s.get("idleTimerDisabled"), f"{res.get('error')} {res.get('phase')}")

    # 8. Backgrounded mid-command: the result arrives once Relay is back, nothing left over.
    raw("chat", "query=" + a.other_chat)
    opened = background(lambda: step("open", {"url": a.page}, timeout=60))
    wait_state(lambda s: s.get("consentVisible"), 15)
    consent_answer(a.udid, "allow")
    opened.join(60)
    running = background(lambda: step("wait", {"seconds": 6}, timeout=90))
    time.sleep(1.5)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "com.apple.Preferences"], capture_output=True)
    time.sleep(10.0)
    sent_in_background = step("snapshot", {}, timeout=30)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
    res = running.join(90)
    time.sleep(2.0)
    s = remote(a.udid, "state")
    check("8. backgrounded mid-command: the result arrives", res.get("ok"), res.get("outcome", ""))
    check("   a command sent in the background is not claimed (client_unavailable)", sent_in_background.get("error") == "client_unavailable",
          str(sent_in_background.get("error")))
    check("   nothing left queued or pending", s.get("queued") == 0 and not s.get("pending"), f"queued {s.get('queued')} pending {s.get('pending')}")
    print("  keep-awake log:", (s.get("keepAwake") or {}).get("log"))

    # 10–17: the independent review's probes (2026-12-03), each as a check. The probe page is served here with a
    # beacon (/tick) that says whether a page still runs after it was closed.
    probe_review(a, step, raw, js, axe, shot, check, wait_state, find, tap_composer, on_screen, send_composer)

    # 9. close: the chip goes.
    step("close", {})
    s = remote(a.udid, "state")
    check("9. close: no agent page, no chip, nothing held", s.get("stage") == "none" and not s.get("chipVisible") and not s.get("idleTimerDisabled"))
    shot("10-after-close.png", "after close: the DM, no chip")

    passed = sum(1 for c in checks if c["ok"])
    print(f"\n{passed}/{len(checks)} checks passed")
    json.dump({"mode": "offscreen", "checks": checks, "shots": shots, "log": log}, open(os.path.join(out, "index.json"), "w"), indent=1, ensure_ascii=False)
    print("index:", os.path.join(out, "index.json"))
    if passed != len(checks):
        sys.exit(1)


class ProbeServer:
    """tools/relay-agent-browser-testpage on 127.0.0.1:8919, counting /tick?id=<page> beacons (offscreen-probe.html)."""

    def __init__(self, port=8919):
        import http.server
        import functools
        ticks = self.ticks = {}
        beacons = self.beacons = []
        root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-agent-browser-testpage")

        class Handler(http.server.SimpleHTTPRequestHandler):
            def do_GET(self):
                if self.path.startswith("/tick"):
                    from urllib.parse import urlparse, parse_qs
                    q = parse_qs(urlparse(self.path).query)
                    page = (q.get("id") or ["page"])[0]
                    ticks[page] = ticks.get(page, 0) + 1
                    beacons.append((time.time(), page, int((q.get("n") or ["0"])[0])))
                    self.send_response(204)
                    self.end_headers()
                    return
                super().do_GET()

            def log_message(self, *args):
                pass
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(Handler, directory=root))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{port}/offscreen-probe.html"

    def count(self, page):
        return self.ticks.get(page, 0)

    def after(self, since):
        """The beacons that arrived after `since`: (seconds after it, page, the page's beacon number)."""
        return [(round(t - since, 2), page, n) for t, page, n in self.beacons if t > since]

    def stop(self):
        self.server.shutdown()


def probe_review(a, step, raw, js, axe, shot, check, wait_state, find, tap_composer, on_screen, send_composer):
    """The review's probes (docs/relay-agent-offscreen.md, "Review", second review): the file picker, geolocation and
    Web Audio on a staged page; an opener and its popup after close and after Stop; a command during the unwatch;
    Stop during a running command and the keep-awake; the person typing on the watched page; a dismissed keyboard
    while the agent clicks; a crashed page."""
    server = ProbeServer()
    try:
        _probe_review(a, step, raw, js, axe, shot, check, wait_state, find, tap_composer, on_screen, send_composer, server)
    finally:
        server.stop()


def _probe_review(a, step, raw, js, axe, shot, check, wait_state, find, tap_composer, on_screen, send_composer, server):
    def state():
        return remote(a.udid, "state")

    def allow_if_asked(timeout=8):
        s = wait_state(lambda s: s.get("consentVisible") or not s.get("running"), timeout)
        if s.get("consentVisible"):
            consent_answer(a.udid, "allow")

    def open_probe():
        opening = background(lambda: step("open", {"url": server.url}, timeout=90))
        allow_if_asked()
        return opening.join(90) or {}

    picker_words = ("Photo Library", "Choose File", "Take Photo")

    # 10. The file picker never shows over the chat.
    r = open_probe()
    check("10. the probe page opens offscreen", r.get("ok") and (state().get("stage") == "offscreen"), r.get("outcome", "")[:100])
    upload = find(r.get("observation"), "file")
    chooser = find(r.get("observation"), "choose file")
    r1 = step("click", {"index": upload}) if upload is not None else {}
    time.sleep(1.0)
    shown1 = [w for w in picker_words if on_screen(w)]
    shot("11-file-click.png", "the agent clicked <input type=file> offscreen: no picker over the chat")
    r2 = step("click", {"index": chooser}) if chooser is not None else {}
    time.sleep(1.0)
    shown2 = [w for w in picker_words if on_screen(w)]
    check("    a click on <input type=file>: no picker, file_input_blocked", r1.get("error") == "file_input_blocked" and not shown1,
          f"{r1.get('error')} shown {shown1}")
    check("    a script's f.click(): no picker, file_input_blocked", r2.get("error") == "file_input_blocked" and not shown2,
          f"{r2.get('error')} shown {shown2}")
    check("    the result suggests a hand-over", "hand_over" in (r1.get("outcome") or ""), (r1.get("outcome") or "")[:120])

    # 11. Geolocation and Web Audio stay denied on the stage.
    r = step("snapshot", {})
    r = step("click", {"index": find(r.get("observation"), "where am i")})
    time.sleep(1.5)
    geo = js("return String(window.__geo)")
    alert = on_screen("Would Like to Use") or on_screen("Allow Once")
    check("11. geolocation on a staged page: denied, no system prompt", geo == "error 1" and not alert, f"geo {geo} prompt {alert}")
    r = step("snapshot", {})
    step("click", {"index": find(r.get("observation"), "play sound")})
    time.sleep(1.0)
    audio = js("return window.__ctx ? window.__ctx.state : String(window.__ctxError)")
    check("    Web Audio on a staged page stays suspended", audio == "suspended", f"AudioContext {audio}")

    # 12. A popup and its opener: close and Stop close both, and neither runs after.
    def popup_then(end):
        r = open_probe()
        before = server.count("popup")
        step("click", {"index": find(r.get("observation"), "open a window")})
        s = wait_state(lambda s: s.get("stagePages", 0) >= 2 or s.get("openers", 0) >= 1, 8)
        opened = s.get("stagePages", 0) >= 2
        closed_at = time.time()
        end()
        time.sleep(1.5)
        s = state()
        # Beacons sent just before the close may still arrive for a moment (measured: one or two in the first
        # seconds, from pages already released or at about:blank); a page still running sends one every 0.5 s (1 s
        # when throttled), so the window starts 4 s after the close.
        time.sleep(3.0)
        page_ticks, popup_ticks = server.count("page"), server.count("popup")
        time.sleep(4.0)
        still = (server.count("page") - page_ticks, server.count("popup") - popup_ticks)
        print("  beacons after the close (s, page, n):", server.after(closed_at))
        return opened and server.count("popup") > before, s, still

    opened, s, still = popup_then(lambda: step("close", {}))
    check("12. close with a popup over its opener: both closed, the stage empty, neither runs after",
          opened and s.get("stagePages") == 0 and s.get("stagedScreens") == 0 and s.get("stage") == "none" and still == (0, 0)
          and not s.get("closedWebViewsAlive"),
          f"popup opened {opened}, stagePages {s.get('stagePages')} stagedScreens {s.get('stagedScreens')} ticks after {still}, closed web views alive {s.get('closedWebViewsAlive')}")
    r = step("snapshot", {})
    check("    a snapshot after close finds no page (no opener comes back)", r.get("error") == "no_browser", r.get("error") or r.get("url"))
    opened, s, still = popup_then(lambda: raw("agent-browser", "do=stop"))
    check("    Stop with a popup over its opener: both closed, neither runs after",
          opened and s.get("stagePages") == 0 and s.get("stagedScreens") == 0 and still == (0, 0) and not s.get("closedWebViewsAlive"),
          f"popup opened {opened}, stagePages {s.get('stagePages')} ticks after {still}, closed web views alive {s.get('closedWebViewsAlive')}")

    # 13. A command during the unwatch keeps the page.
    r = open_probe()
    raw("agent-browser", "do=watch")
    wait_state(lambda s: s.get("stage") == "watched", 8)
    time.sleep(1.0)
    raw("agent-browser", "do=unwatch")
    time.sleep(0.25)
    r = step("snapshot", {})
    s = wait_state(lambda s: s.get("stage") == "offscreen", 5)
    check("13. a snapshot 0.25 s into the unwatch acts on the page (no no_browser) and it lands on the stage",
          r.get("ok") and "offscreen-probe" in (r.get("url") or "") and s.get("stage") == "offscreen" and s.get("transitScreens") == 0,
          f"{r.get('error') or r.get('url')} stage {s.get('stage')}")

    # 14. Stop during a running command: the phone may sleep at once, and the command does not report success.
    running = background(lambda: step("wait", {"seconds": 8}, timeout=60))
    held = wait_state(lambda s: (s.get("keepAwake") or {}).get("held"), 4)
    raw("agent-browser", "do=stop")
    s1 = state()
    res = running.join(60) or {}
    time.sleep(1.0)
    s2 = state()
    check("14. Stop mid-wait: keep-awake released at once and stays released; the wait answers stopped",
          (held.get("keepAwake") or {}).get("held") and not (s1.get("keepAwake") or {}).get("held") and not (s2.get("keepAwake") or {}).get("held")
          and not s2.get("idleTimerDisabled") and res.get("error") == "stopped",
          f"held before {(held.get('keepAwake') or {}).get('held')}, after Stop {(s1.get('keepAwake') or {}).get('held')}, later {(s2.get('keepAwake') or {}).get('held')}, wait {res.get('error')}")

    # 15. The person types on the watched page: the bot's typing is refused, never mixed into hers.
    r = open_probe()
    email = find(r.get("observation"), "email")
    raw("agent-browser", "do=watch")
    wait_state(lambda s: s.get("stage") == "watched", 8)
    time.sleep(1.2)
    # A real finger on the page's email field: its place in the page plus the web view's place on screen.
    frame = state().get("agentWebViewFrame") or [0, 0, 0, 0]
    rect = json.loads(js("const r = document.getElementById('email').getBoundingClientRect(); return JSON.stringify([r.left + r.width / 2, r.top + r.height / 2])") or "[0, 0]")
    tap_at = (int(frame[0] + rect[0]), int(frame[1] + rect[1]))
    axe("tap", "-x", tap_at[0], "-y", tap_at[1])
    time.sleep(0.8)
    axe("type", "carol")
    r = step("type", {"index": email, "text": "bot@example.com"})
    time.sleep(0.5)
    axe("type", "@example.org")
    time.sleep(0.5)
    value = js("return document.getElementById('email').value")
    shot("12-person-typing-watched.png", "carol types in the watched page's field; the bot's type was refused")
    check("15. the person types on the watched page: the bot's type answers person_typing, her text is intact",
          r.get("error") == "person_typing" and "bot@" not in (value or "") and (value or "").startswith("carol"),
          f"{r.get('error')} value {value!r} (tapped at {tap_at})")
    axe("tap", "--id", "relay-agent-browser-minimize")
    wait_state(lambda s: s.get("stage") == "offscreen", 8)

    # 16. A keyboard the person dismissed stays down while the agent clicks and types on the staged page.
    tap_composer()
    time.sleep(0.6)
    axe("type", "Draft")
    time.sleep(0.4)
    # She dismisses the keyboard: a tap on the chat's background (Telegram's tap-to-dismiss), near the top right.
    axe("tap", "-x", 300, "-y", 200)
    time.sleep(1.0)
    before = state()
    r = step("snapshot", {})
    email = find(r.get("observation"), "email")
    r1 = step("click", {"index": email})
    r2 = step("type", {"index": email, "text": "agent@example.com"})
    time.sleep(1.0)
    after = state()
    shot("13-dismissed-keyboard-stays-down.png", "the person dismissed the keyboard; the agent clicked and typed offscreen")
    check("16. a dismissed keyboard stays down while the agent clicks and types offscreen",
          r1.get("ok") and r2.get("ok") and "Text" not in (before.get("firstResponder") or "") and not after.get("firstResponderInStage")
          and after.get("firstResponder") == before.get("firstResponder"),
          f"first responder before {before.get('firstResponder')!r}, after {after.get('firstResponder')!r}, in stage {after.get('firstResponderInStage')}")
    focus = js("return JSON.stringify([document.activeElement && document.activeElement.id, document.getElementById('email').value])")
    check("    the agent's page has the field focused and the text (focus is not blurred away)", '"email"' in (focus or "") and "agent@example.com" in (focus or ""), focus)
    # The draft goes (to the other chat), so the composer is empty for what follows.
    tap_composer()
    time.sleep(0.4)
    send_composer()

    # 18. A hand-over on a field that does not navigate: carol types there and taps Done; the bot's next commands
    # run (her typing does not lock the bot out).
    r = step("snapshot", {})
    email = find(r.get("observation"), "email")
    step("hand_over", {"reason": "email", "message": "Please type your email, then tap Done.", "index": email})
    raw("agent-browser", "do=watch")
    wait_state(lambda s: s.get("stage") == "watched" and s.get("requestCard"), 8)
    time.sleep(1.2)
    frame = state().get("agentWebViewFrame") or [0, 0, 0, 0]
    rect = json.loads(js("const r = document.getElementById('email').getBoundingClientRect(); return JSON.stringify([r.left + r.width / 2, r.top + r.height / 2])") or "[0, 0]")
    axe("tap", "-x", int(frame[0] + rect[0]), "-y", int(frame[1] + rect[1]))
    time.sleep(0.8)
    axe("type", "carol@example.org")
    time.sleep(0.3)
    axe("tap", "--id", "relay-agent-request-done")
    time.sleep(1.0)
    r = step("snapshot", {})
    email = find(r.get("observation"), "email")
    r1 = step("click", {"index": email})
    r2 = step("type", {"index": email, "text": "bot@example.com"})
    value = js("return document.getElementById('email').value")
    check("18. after a hand-over on a field that does not navigate, Done: the bot's click and type run",
          r1.get("ok") and r2.get("ok") and value == "bot@example.com",
          f"click {r1.get('error') or 'ok'}, type {r2.get('error') or 'ok'}, value {value!r}")
    axe("tap", "--id", "relay-agent-browser-minimize")
    wait_state(lambda s: s.get("stage") == "offscreen", 8)

    # 19. What a staged page can reach: the share sheet, the clipboard, full screen, a passkey. Nothing shows over
    # the chat, the clipboard is untouched, and the bot is told.
    subprocess.run(["xcrun", "simctl", "pbcopy", a.udid], input=b"carol's clipboard", capture_output=True)
    # The whole page: these buttons are below the first screen (a tap scrolls to its element).
    r = step("snapshot", {"full": True})
    lines, results = [], {}
    for label, var in (("share this page", "__share"), ("copy a text", "__copy"), ("full screen", "__full"), ("sign in with a passkey", "__passkey")):
        rc = step("click", {"index": find(r.get("observation"), label)})
        lines += rc.get("dialogs") or []
        time.sleep(1.0)
        results[var] = js(f"return String(window.{var})")
        r = step("snapshot", {"full": True})
    shown = [w for w in ("AirDrop", "Save to Files", "Use Passkey", "Security Key") if on_screen(w)]
    clipboard = subprocess.run(["xcrun", "simctl", "pbpaste", a.udid], capture_output=True, text=True).stdout
    shot("14-bridges-refused.png", "the agent tapped Share, Copy, Full screen and Passkey on the staged page: nothing over the chat")
    check("19. share, clipboard, full screen and passkey on a staged page: refused, nothing shown, the clipboard untouched",
          all(v == "NotAllowedError" or (k == "__full" and v == "unsupported") for k, v in results.items()) and not shown
          and clipboard == "carol's clipboard",
          f"{results} shown {shown} clipboard {clipboard!r}")
    told = sum(1 for l in lines if "refused" in l)
    check("    the bot is told (dialogs)", told >= (3 if results.get("__full") == "unsupported" else 4), "; ".join(lines)[:240])

    # 20. History under a popup: the opener's sign-in callback lands while the popup is in front; it is the bot's
    # visit, not carol's.
    callback = "cb%d" % int(time.time())
    step("navigate", {"url": server.url + "?cb=" + callback})
    r = step("snapshot", {"full": True})
    step("click", {"index": find(r.get("observation"), "sign-in callback")})
    time.sleep(4.0)
    visits = ((raw("agent-browser", "do=context").get("extra") or {}).get("browsing") or {}).get("visits") or []
    landed = [v for v in visits if "code=" + callback in v.get("url", "")]
    check("20. an opener's callback under a popup is recorded as the bot's visit, never carol's",
          bool(landed) and all(v.get("driver") == "bot" for v in landed), json.dumps(landed)[:240])
    step("close", {})
    open_probe()

    # 21. While the person has the page (a hand-over), what the bot is refused is theirs: her own tap on Copy writes
    # her clipboard. When the bot has the page back, the refusal is back. After Stop, the page she keeps is hers
    # (the current document too).
    def person_taps(element_id):
        js(f"document.getElementById('{element_id}').scrollIntoView({{block: 'center'}}); return 'ok'")
        time.sleep(0.6)
        frame = state().get("agentWebViewFrame") or [0, 0, 0, 0]
        rect = json.loads(js(f"const r = document.getElementById('{element_id}').getBoundingClientRect(); return JSON.stringify([r.left + r.width / 2, r.top + r.height / 2])") or "[0, 0]")
        axe("tap", "-x", int(frame[0] + rect[0]), "-y", int(frame[1] + rect[1]))
        time.sleep(1.2)

    def clipboard():
        return subprocess.run(["xcrun", "simctl", "pbpaste", a.udid], capture_output=True, text=True).stdout

    subprocess.run(["xcrun", "simctl", "pbcopy", a.udid], input=b"carol's clipboard", capture_output=True)
    step("hand_over", {"reason": "copy", "message": "Please tap Copy a text, then Done."})
    raw("agent-browser", "do=watch")
    wait_state(lambda s: s.get("stage") == "watched" and s.get("requestCard"), 8)
    time.sleep(1.0)
    person_taps("copy")
    handed = (js("return String(window.__copy)"), clipboard())
    axe("tap", "--id", "relay-agent-request-done")
    time.sleep(1.0)
    axe("tap", "--id", "relay-agent-browser-minimize")
    wait_state(lambda s: s.get("stage") == "offscreen", 8)
    subprocess.run(["xcrun", "simctl", "pbcopy", a.udid], input=b"carol's clipboard", capture_output=True)
    js("window.__copy = 'unset'; return 'ok'")
    r = step("snapshot", {"full": True})
    step("click", {"index": find(r.get("observation"), "copy a text")})
    time.sleep(1.0)
    back = (js("return String(window.__copy)"), clipboard())
    check("21. during a hand-over the person's own Copy works; when the bot has the page back it is refused again",
          handed == ("written", "planted by the probe") and back == ("NotAllowedError", "carol's clipboard"),
          f"person {handed}, bot after Done {back}")
    raw("agent-browser", "do=watch")
    wait_state(lambda s: s.get("stage") == "watched", 8)
    time.sleep(1.0)
    frame_before = state().get("agentWebViewFrame") or [0, 114, 0, 0]
    raw("agent-browser", "do=stop")
    time.sleep(1.0)
    subprocess.run(["xcrun", "simctl", "pbcopy", a.udid], input=b"carol's clipboard", capture_output=True)
    # The page is hers now (the top browser): her tap on Copy works in the document she has.
    top = lambda c: (raw("agent-browser", "do=js", "which=top", "code=" + c).get("extra") or {}).get("js")
    top("window.__copy = 'unset'; document.getElementById('copy').scrollIntoView({block: 'center'}); return 'ok'")
    time.sleep(0.6)
    s = state()
    rect = json.loads(top("const r = document.getElementById('copy').getBoundingClientRect(); return JSON.stringify([r.left + r.width / 2, r.top + r.height / 2])") or "[0, 0]")
    # The same web view as before Stop, where it was on screen.
    axe("tap", "-x", int(frame_before[0] + rect[0]), "-y", int(frame_before[1] + rect[1]))
    time.sleep(1.2)
    after_stop = (top("return String(window.__copy)"), clipboard())
    check("    after Stop the page she keeps is hers, in the current document too: her Copy works",
          after_stop == ("written", "planted by the probe"), f"{after_stop} (top {s.get('top')})")
    raw("agent-browser", "do=close-browser")
    time.sleep(1.0)
    open_probe()

    # 17. A crashed page: reloaded, and the bot told page_crashed.
    raw("agent-browser", "do=crash-page", "which=agent")
    time.sleep(2.5)
    r = step("snapshot", {})
    r2 = step("snapshot", {})
    check("17. a staged page whose web content process ended: page_crashed, then reloaded", r.get("error") == "page_crashed" and r2.get("ok")
          and "offscreen-probe" in (r2.get("url") or ""), f"{r.get('error')} then {r2.get('ok')} {r2.get('url')}")
    raw("agent-browser", "do=watch")
    wait_state(lambda s: s.get("stage") == "watched", 8)
    time.sleep(1.0)
    raw("agent-browser", "do=crash-page", "which=agent")
    time.sleep(2.5)
    ticks = server.count("page")
    time.sleep(2.0)
    check("    a page the person sees reloads after a crash (WebKit's old behaviour)", server.count("page") > ticks, f"beacons {server.count('page') - ticks} in 2 s")
    axe("tap", "--id", "relay-agent-browser-minimize")
    wait_state(lambda s: s.get("stage") == "offscreen", 8)
    step("snapshot", {})
    step("close", {})


def tasks_review_cases(a, base, token, log, cases):
    """--tasks, the review's risks (docs/relay-agent-tasks.md, "Smoke --tasks" 12, 13, 15–20) on the device. Returns
    (checks, shots). The second bot (13, 20) is --second-token-file / --second-channel (a bot in a DM with the person).
     12. unknown and closed tasks: snapshot in a never-opened task answers no_browser, status and close answer ok;
         close {all: true} with a running and a queued command in another task: both answer no_browser (closed)
     13. two bots at once: consent once per bot; neither bot's status lists the other's tasks; busy names no other bot
     15. cancel across tasks: cancelling B's queued command leaves A's queue
     16. a popup inside a task (oauth-opener.html): it stays in its task's stack; closing the task closes both; the
         other task is untouched (its url and load marker)
     17. relaunch with two tasks running and two handed over: both running commands answer app_restarted, both
         hand-overs end app_lost
     18. background and foreground with two tasks running: both commands answer once Relay is back, nothing pending,
         the paused notification names both tasks
     19. offscreen off: two tasks' commands take turns on the visible browser (the command log never overlaps), and
         the view's client_features lacks tasks
     20. attribution: each task's visits are driver bot with the bot and the task's title; carol's own browse is the
         person's and the context's page; page_text of the second bot never reads the first bot's task page
     23. a handed-over page stays its bot's: the person's navigation on it (a secret query) never reaches bot 2
     22. a lone bot over its share: it holds all N pages busy; a second bot's open gets a page within seconds, the
         first keeps N − 1, its evicted task hears task_closed evicted"""
    import importlib.util
    tools = os.path.dirname(os.path.abspath(__file__))
    spec = importlib.util.spec_from_file_location("relay_agent_tasks_sites", os.path.join(tools, "relay-agent-tasks-sites.py"))
    sites_module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(sites_module)
    sites = sites_module.TaskSites()
    out = a.shots or a.out
    os.makedirs(out, exist_ok=True)
    checks, shots = [], []
    token2 = open(a.second_token_file).read().strip() if a.second_token_file else None
    channel2 = a.second_channel
    _, me = http(base, token, "GET", "/api/v4/users/me")
    bot = me.get("id", "")
    bot2 = ""
    if token2:
        _, me2 = http(base, token2, "GET", "/api/v4/users/me")
        bot2 = me2.get("id", "")
    run = str(int(time.time()))[-6:]
    T = lambda name: f"{name}{run}"
    site_a, site_b = f"127.0.0.1:{sites.port_a}", f"127.0.0.1:{sites.port_b}"
    shop_a, shop_b = f"http://{site_a}/index.html", f"http://{site_b}/index.html"
    art_a, art_b = f"http://{site_a}/article.html", f"http://{site_b}/article.html"

    def key(t, which=1):
        return f"{bot if which == 1 else bot2}/{t}"

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": str(detail)[:400]})
        print(("PASS " if ok else "FAIL ") + name + (f" — {str(detail)[:300]}" if detail else ""), flush=True)
        return ok

    def raw(*args):
        r = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid] + list(args), capture_output=True, text=True)
        try:
            return json.loads(r.stdout)
        except ValueError:
            return {"ok": False, "error": (r.stderr or r.stdout).strip()[:200]}

    def state():
        return remote(a.udid, "state")

    def wait_state(pred, timeout=15.0):
        end = time.time() + timeout
        st = {}
        while time.time() < end:
            st = state()
            if pred(st):
                return st
            time.sleep(0.5)
        return st

    def entry(st, t, which=1):
        return next((x for x in st.get("tasks", []) if x.get("key") == key(t, which)), {})

    def shot(name, what, command_line=""):
        path = os.path.join(out, name)
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", path], capture_output=True)
        shots.append({"file": name, "what": what, "when": time.strftime("%Y-%m-%dT%H:%M:%S"), "command": command_line or "xcrun simctl io <udid> screenshot"})
        print("  screenshot:", path)

    def cmd(t, action, args=None, timeout=60, title=None, root_id=None, which=1, cid=None):
        tok, ch = (token, a.channel) if which == 1 else (token2, channel2)
        res = command(base, tok, a.user, ch, action, args, timeout, cid=cid, task=t, title=title, root_id=root_id)
        res.pop("image_base64", None)
        log.append({"bot": which, "task": t, "action": action, "args": args, "result": {k: v for k, v in res.items() if k != "observation"}})
        print(f"  [bot{which} {t or 'default'}] {action} -> ok={res.get('ok')} err={res.get('error')} task={res.get('task')} ({res.get('_seconds')}s) {(res.get('url') or '')[:60]}", flush=True)
        return res

    def open_allowing(t, url, title=None, answer="allow", which=1):
        pending = background(lambda: cmd(t, "open", {"url": url}, title=title, which=which))
        asked = False
        while pending.alive():
            if state().get("consentVisible"):
                asked = True
                raw("agent-browser", "do=" + answer)
            time.sleep(0.7)
        return pending.join(5) or {}, asked

    def js(t, code, which=1):
        return (raw("agent-browser", "do=js", "which=agent", "task=" + key(t, which), "code=" + code).get("extra") or {}).get("js")

    def reset():
        raw("agent-browser", "do=offscreen", "on=1")
        raw("agent-browser", "do=frames", "on=1")
        raw("agent-browser", "do=max-pages", "n=0")
        raw("agent-browser", "do=evict-after", "s=90")
        raw("agent-browser", "do=stop-all")
        time.sleep(1.0)

    def handover_state(hid, which=1):
        _, view = http(base, token if which == 1 else token2, "GET", PLUGIN + f"/v2/handovers/{hid}")
        return view.get("state")

    want = lambda n: (not cases) or str(n) in cases
    try:
        reset()
        raw("agent-browser", "do=allow-always")

        if want(12):
            r1 = cmd(T("never"), "snapshot")
            r2 = cmd(T("never"), "status")
            r3 = cmd(T("never"), "close")
            check("12. a never-opened task: snapshot no_browser, status and close ok", r1.get("error") == "no_browser" and r2.get("ok") and r3.get("ok"), [r1.get("error"), r2.get("ok"), r3.get("ok")])
            A, B = T("a12"), T("b12")
            open_allowing(A, shop_a, "shop", answer="allow-always")
            open_allowing(B, shop_b, "news", answer="allow-always")
            running = background(lambda: cmd(B, "wait", {"seconds": 12}, timeout=40))
            wait_state(lambda st: entry(st, B).get("running") == "wait", 10)
            queued = background(lambda: cmd(B, "snapshot"))
            wait_state(lambda st: entry(st, B).get("queue") == 1, 10)
            rc = cmd(A, "close", {"all": True})
            rr, rq = running.join(40) or {}, queued.join(40) or {}
            check("12. close {all: true}: ok, and B's running and queued commands answer no_browser (closed)",
                  rc.get("ok") and rr.get("error") == "no_browser" and rr.get("task_closed") == "closed" and rq.get("error") == "no_browser" and rq.get("task_closed") == "closed",
                  [rc.get("outcome"), rr.get("error"), rr.get("task_closed"), rq.get("error"), rq.get("task_closed")])
            st = state()
            check("12. no task of the bot is left", not [x for x in st.get("tasks", []) if x.get("bot") == bot], [x.get("key") for x in st.get("tasks", [])])

        if want(15):
            reset()
            A, B = T("a15"), T("b15")
            open_allowing(A, shop_a, "shop", answer="allow-always")
            open_allowing(B, shop_b, "news", answer="allow-always")
            wa = background(lambda: cmd(A, "wait", {"seconds": 6}, timeout=40))
            wb = background(lambda: cmd(B, "wait", {"seconds": 6}, timeout=40))
            wait_state(lambda st: entry(st, A).get("running") == "wait" and entry(st, B).get("running") == "wait", 10)
            cid_a, cid_b = str(uuid.uuid4()), str(uuid.uuid4())
            qa = background(lambda: cmd(A, "snapshot", cid=cid_a))
            qb = background(lambda: cmd(B, "snapshot", cid=cid_b))
            wait_state(lambda st: entry(st, A).get("queue") == 1 and entry(st, B).get("queue") == 1, 10)
            status, view = http(base, token, "POST", PLUGIN + f"/v2/commands/{cid_b}/cancel")
            rqb, rqa = qb.join(40) or {}, qa.join(40) or {}
            wa.join(40)
            wb.join(40)
            check("15. cancelling B's queued command answers cancelled; A's queued command runs", rqb.get("error") == "cancelled" and rqa.get("ok") and rqa.get("task") == A,
                  [status, view.get("state") or view.get("error"), rqb.get("error"), rqa.get("ok")])
            cmd(A, "close")
            cmd(B, "close")

        if want(13) and token2:
            reset()
            raw("agent-browser", "do=forget")
            raw("agent-browser", "do=max-pages", "n=4")
            A, B, X, Y, Z = T("a13"), T("b13"), T("x13"), T("y13"), T("z13")
            ra, asked_a = open_allowing(A, shop_a, "shop")
            rb, asked_b = open_allowing(B, shop_b, "news")
            rx, asked_x = open_allowing(X, art_a, "two-x", which=2)
            ry, asked_y = open_allowing(Y, art_b, "two-y", which=2)
            check("13. consent once per bot (bot 1: A asked, B not; bot 2: X asked, Y not)", asked_a and not asked_b and asked_x and not asked_y and all(r.get("ok") for r in (ra, rb, rx, ry)),
                  [asked_a, asked_b, asked_x, asked_y, [r.get("error") for r in (ra, rb, rx, ry)]])
            shot("review-13-two-bots.png", "two bots, two tasks each: the chip's stack of four")
            s1 = cmd(A, "status")
            s2 = cmd(X, "status", which=2)
            t1 = sorted(x.get("task") for x in s1.get("tasks") or [])
            t2 = sorted(x.get("task") for x in s2.get("tasks") or [])
            check("13. each bot's status lists only its own tasks", t1 == sorted([A, B]) and t2 == sorted([X, Y]), [t1, t2])
            rz = cmd(Z, "open", {"url": art_b}, which=2)
            text = json.dumps({k: v for k, v in rz.items() if not k.startswith("_")})
            check("13. busy for bot 2 names no other bot, title or site; reason device_full", rz.get("error") == "busy" and rz.get("reason") == "device_full" and bot not in text and "Agent Browser" not in text and "shop" not in text and "news" not in text and site_a not in text,
                  text[:300])
            # N = 3 with bot 1's A and bot 2's X and Y: bot 2 is at its own cap (N − 1 while bot 1 browses).
            cmd(B, "close")
            raw("agent-browser", "do=max-pages", "n=3")
            rz2 = cmd(Z, "open", {"url": art_b}, which=2)
            check("13. bot 2 at N − 1 while bot 1 browses: busy, bot_limit", rz2.get("error") == "busy" and rz2.get("reason") == "bot_limit" and rz2.get("your_pages") == 2, [rz2.get("error"), rz2.get("reason"), rz2.get("your_pages")])
            for t in (A, B):
                cmd(t, "close")
            for t in (X, Y):
                cmd(t, "close", which=2)
            raw("agent-browser", "do=max-pages", "n=0")
        elif want(13):
            check("13. two bots at once (needs --second-token-file and --second-channel)", False, "no second bot")

        if want(14):
            reset()
            raw("agent-browser", "do=forget")
            A, B = T("a14"), T("b14")
            open_allowing(A, shop_a, "shop", answer="allow")
            open_allowing(B, shop_b, "news", answer="allow")
            ea = background(lambda: cmd(A, "eval", {"code": "return document.title", "purpose": "read the title (A)"}))
            eb = background(lambda: cmd(B, "eval", {"code": "return location.pathname", "purpose": "read the path (B)"}))
            st = wait_state(lambda st: st.get("evalPromptsQueued", 0) >= 2, 20)
            first = (st.get("evalPromptsQueued"), st.get("evalPrompt", ""))
            cards = (st.get("presence") or "").count("card:")
            shot("review-14-one-code-card.png", "two code questions: one card shown, the other queued")
            raw("agent-browser", "do=eval-once")
            st = wait_state(lambda st: st.get("evalPromptsQueued", 0) == 1, 10)
            second = (st.get("evalPromptsQueued"), st.get("evalPrompt", ""))
            raw("agent-browser", "do=eval-deny")
            ra, rb = ea.join(60) or {}, eb.join(60) or {}
            check("14. two tasks' evals: one code card at a time, the other queued", first[0] == 2 and cards == 1 and second[0] == 1 and first[1] != second[1], [first[0], cards, second[0], first[1][:60], second[1][:60]])
            check("14. each answered on its own: one ran (Run Once), one denied", sorted([bool(ra.get("ok")), bool(rb.get("ok"))]) == [False, True] and "denied" in (ra.get("error"), rb.get("error")),
                  [ra.get("ok"), ra.get("error"), rb.get("ok"), rb.get("error")])
            raw("agent-browser", "do=allow-always")
            cmd(A, "close")
            cmd(B, "close")

        if want(16):
            reset()
            A, B = T("a16"), T("b16")
            ra, _ = open_allowing(A, f"http://{site_a}/oauth-opener.html", "signin", answer="allow-always")
            rb, _ = open_allowing(B, shop_b, "news", answer="allow-always")
            load_b = js(B, "window.__smokeLoad = window.__smokeLoad || String(Math.random()); return window.__smokeLoad")
            snap = cmd(A, "snapshot")
            button = find(snap.get("observation"), "(popup)")
            rc = cmd(A, "click", {"index": button}) if button is not None else {"ok": False}
            st = wait_state(lambda st: entry(st, A).get("openers") == 1, 15)
            check("16. the popup goes on A's stack (A's commands act on it)", rc.get("ok") and entry(st, A).get("openers") == 1 and "oauth-provider" in entry(st, A).get("url", ""),
                  [rc.get("outcome"), entry(st, A).get("openers"), entry(st, A).get("url")])
            check("16. B is untouched (its page and load marker)", entry(st, B).get("openers") == 0 and site_b in entry(st, B).get("url", "") and js(B, "return window.__smokeLoad || ''") == load_b, entry(st, B).get("url"))
            pages_before = st.get("stagePages", 0)
            cmd(A, "close")
            st = wait_state(lambda st: not entry(st, A), 10)
            check("16. closing A closes the popup and its opener; B stays", not entry(st, A) and entry(st, B).get("live") and st.get("stagePages", 0) == pages_before - 2,
                  [pages_before, st.get("stagePages"), [x.get("key") for x in st.get("tasks", [])]])
            cmd(B, "close")

        if want(17):
            reset()
            raw("agent-browser", "do=max-pages", "n=5")
            A, B, C, D = T("a17"), T("b17"), T("c17"), T("d17")
            for t, url, title in ((A, shop_a, "ho-a"), (B, shop_b, "ho-b"), (C, art_a, "run-c"), (D, art_b, "run-d")):
                open_allowing(t, url, title, answer="allow-always")
            ha = cmd(A, "hand_over", {"reason": "a", "message": "Please check A"})
            hb = cmd(B, "hand_over", {"reason": "b", "message": "Please check B"})
            wc = background(lambda: cmd(C, "wait", {"seconds": 25}, timeout=60))
            wd = background(lambda: cmd(D, "wait", {"seconds": 25}, timeout=60))
            st = wait_state(lambda st: entry(st, C).get("running") == "wait" and entry(st, D).get("running") == "wait", 15)
            check("17. two tasks handed over and two running", ha.get("ok") and hb.get("ok") and entry(st, C).get("running") == "wait" and entry(st, D).get("running") == "wait",
                  [ha.get("error"), hb.get("error"), entry(st, C).get("running"), entry(st, D).get("running")])
            shot("review-17-before-relaunch.png", "before the relaunch: two hand-overs, two waits")
            subprocess.run(["xcrun", "simctl", "terminate", a.udid, "org.relaychat.Relay"], capture_output=True)
            time.sleep(2.0)
            subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
            rc, rd = wc.join(60) or {}, wd.join(60) or {}
            check("17. both running commands answer app_restarted (their own task)", rc.get("error") == "app_restarted" and rd.get("error") == "app_restarted" and rc.get("task") == C and rd.get("task") == D,
                  [rc.get("error"), rc.get("task"), rd.get("error"), rd.get("task")])
            end = time.time() + 30
            states = (None, None)
            while time.time() < end:
                states = (handover_state(ha.get("handover_id") or ha.get("_id")), handover_state(hb.get("handover_id") or hb.get("_id")))
                if states == ("app_lost", "app_lost"):
                    break
                time.sleep(1.0)
            check("17. both hand-overs end app_lost", states == ("app_lost", "app_lost"), states)
            wait_state(lambda st: "tasks" in st, 30)
            reset()

        if want(18):
            reset()
            A, B = T("a18"), T("b18")
            open_allowing(A, shop_a, "shop", answer="allow-always")
            open_allowing(B, shop_b, "news", answer="allow-always")
            wa = background(lambda: cmd(A, "wait", {"seconds": 8}, timeout=60))
            wb = background(lambda: cmd(B, "wait", {"seconds": 8}, timeout=60))
            wait_state(lambda st: entry(st, A).get("running") == "wait" and entry(st, B).get("running") == "wait", 15)
            subprocess.run(["xcrun", "simctl", "launch", a.udid, "com.apple.Preferences"], capture_output=True)
            time.sleep(4.0)
            subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
            ra, rb = wa.join(60) or {}, wb.join(60) or {}
            st = wait_state(lambda st: not st.get("pending") and st.get("queued", 1) == 0, 15)
            check("18. backgrounded mid-command: both tasks' commands answer, each its own", ra.get("task") == A and rb.get("task") == B and ra.get("ok") is not None and rb.get("ok") is not None,
                  [ra.get("ok"), ra.get("error"), rb.get("ok"), rb.get("error")])
            check("18. after the foreground: nothing pending, nothing queued, both pages live", not st.get("pending") and st.get("queued") == 0 and entry(st, A).get("live") and entry(st, B).get("live"),
                  [st.get("pending"), st.get("queued"), entry(st, A).get("live"), entry(st, B).get("live")])
            paused = [n for n in st.get("notifications", []) if "paused" in n]
            check("18. the paused notification names both tasks", any("2 agent tasks paused" in n and "shop" in n and "news" in n for n in paused), paused[-1:])
            cmd(A, "close")
            cmd(B, "close")

        if want(19):
            reset()
            raw("agent-browser", "do=offscreen", "on=0")
            A, B = T("a19"), T("b19")
            res = {A: [], B: []}

            def turns(t, url):
                r, _ = open_allowing(t, url, answer="allow-always")
                res[t].append(r)
                for _ in range(3):
                    res[t].append(cmd(t, "snapshot"))
            hs = [background(lambda: turns(A, shop_a)), background(lambda: turns(B, art_b))]
            for h in hs:
                h.join(240)
            st = state()
            logs = [e for e in st.get("commandLog", []) if e.get("task") == "/*"]
            overlap = False
            depth = 0
            for e in sorted(logs[-40:], key=lambda e: e.get("t", 0)):
                depth += 1 if e.get("phase") == "start" else -1
                overlap = overlap or depth > 1
            allres = res[A] + res[B]
            check("19. offscreen off: both tasks' commands answer, taking turns (one queue: the command log never overlaps)", all(r.get("ok") for r in allres) and len(allres) == 8 and not overlap,
                  [[r.get("error") for r in allres], overlap])
            check("19. the view's client_features lacks tasks", all("tasks" not in (r.get("_client_features") or []) for r in allres), [r.get("_client_features") for r in allres[:2]])
            cmd(A, "close")
            raw("agent-browser", "do=offscreen", "on=1")

        if want(20) and token2:
            reset()
            raw("agent-browser", "do=clear-history")
            A, B, X = T("a20"), T("b20"), T("x20")
            open_allowing(A, shop_a, "shop", answer="allow-always")
            open_allowing(B, shop_b, "news", answer="allow-always")
            open_allowing(X, art_a, "two-x", answer="allow-always", which=2)
            cmd(A, "scroll", {"direction": "down"})
            cmd(B, "scroll", {"direction": "down"})
            raw("agent-browser", "do=browse", "url=" + art_b)
            time.sleep(4.0)
            ctx = (raw("agent-browser", "do=context").get("extra") or {}).get("browsing") or {}
            visits = ctx.get("visits") or []

            def visit(url):
                return [v for v in visits if v.get("url", "").startswith(url)]
            va, vb, vx, vp = visit(shop_a), visit(shop_b), visit(art_a), visit(art_b)
            check("20. A's and B's visits are driver bot with their bot and titles; X's with bot 2's",
                  va and all(v["driver"] == "bot" and v.get("task") == "shop" and v.get("botId") == bot for v in va)
                  and vb and all(v["driver"] == "bot" and v.get("task") == "news" for v in vb)
                  and vx and all(v["driver"] == "bot" and v.get("botId") == bot2 and v.get("task") == "two-x" for v in vx),
                  [(v.get("url"), v.get("driver"), v.get("task")) for v in visits[-6:]])
            descriptor = ctx.get("descriptor") or ctx.get("nextDescriptor") or {}
            page = (descriptor.get("page") if isinstance(descriptor, dict) else None) or {}
            check("20. carol's own browse is the person's, and the context's page", vp and all(v["driver"] == "person" for v in vp) and page.get("url", "").startswith(art_b),
                  [[(v.get("driver"), v.get("url")) for v in vp], page.get("url"), page.get("driver")])
            # Bot 1 reads its own task page (a secret on it), then bot 2 asks, with and without the address, while the page
            # is open and after bot 1 closed it: the secret never reaches bot 2 in any field.
            S20 = T("s20")
            cmd(A, "close")
            open_allowing(S20, sites.url_a, "mail", answer="allow-always")
            own = cmd(S20, "page_text", {"url": sites.url_a})
            check("20. bot 1's page_text reads its own task page (the secret)", own.get("ok") and sites.word in json.dumps(own), [own.get("ok"), own.get("error")])
            leaks = []
            for label in ("open", "closed"):
                if label == "closed":
                    cmd(S20, "close")
                    time.sleep(1.5)
                for args in ({}, {"url": sites.url_a}):
                    r = cmd(X, "page_text", args, which=2)
                    if sites.word in json.dumps(r):
                        leaks.append((label, args, r.get("source"), r.get("url")))
            check("20. bot 2's page_text never carries bot 1's secret (with and without url, page open and closed)", not leaks, leaks)
            kept = [x for x in ((raw("agent-browser", "do=context").get("extra") or {}).get("browsing") or {}).get("snapshots", []) if str(sites.port_a) in x.get("url", "") and "nonce" in x.get("url", "")]
            check("20. no text of bot 1's page is kept on the device", not kept, kept)
            rt = cmd(X, "page_text", {"url": shop_b}, which=2)
            check("20. bot 2's page_text never reads bot 1's task page", not (rt.get("ok") and rt.get("source") == "live" and site_b in (rt.get("url") or "") and "index.html" in (rt.get("url") or "")),
                  [rt.get("ok"), rt.get("error"), rt.get("source"), rt.get("url")])
            ro = cmd(B, "page_text", {"url": shop_b})
            check("20. bot 1's page_text reads its own task's page", ro.get("ok") and ro.get("source") == "live" and site_b in (ro.get("url") or ""), [ro.get("ok"), ro.get("error"), ro.get("source")])
            shot("review-20-attribution.png", "carol's own browser on top (site B's article) while three task pages are staged")
            raw("agent-browser", "do=close-browser")
            for t in (A, B):
                cmd(t, "close")
            cmd(X, "close", which=2)
        elif want(20):
            check("20. attribution (needs --second-token-file and --second-channel)", False, "no second bot")
        # The independent review's points (2026-12-03), each failing without its fix where there was one.
        if want("a") and token2:
            reset()
            raw("agent-browser", "do=clear-history")
            A, X = T("aa"), T("xa")
            secret_a = shop_a + "?secret=abc123"
            open_allowing(A, secret_a, "shop", answer="allow-always")
            open_allowing(X, art_a, "two-x", answer="allow-always", which=2)
            raw("agent-browser", "do=browse", "url=" + art_b)
            time.sleep(3.0)
            raw("agent-browser", "do=close-browser")
            time.sleep(1.5)
            d2 = ((raw("agent-browser", "do=context", "bot=" + bot2).get("extra") or {}).get("browsing") or {}).get("descriptor") or {}
            d1 = ((raw("agent-browser", "do=context", "bot=" + bot).get("extra") or {}).get("browsing") or {}).get("descriptor") or {}
            raw("agent-browser", "do=context", "bot=")
            urls2 = [((d2.get("page") or {}).get("url") or "")] + [e.get("url", "") for e in d2.get("recent") or []]
            urls1 = [e.get("url", "") for e in d1.get("recent") or []]
            check("a. the context for bot 2's DM lists no page of bot 1's task (and no query of it)", not any("/index.html" in u and site_a in u for u in urls2) and not any("secret" in u for u in urls2)
                  and any(art_a in u for u in urls2), urls2)
            check("a. the context for bot 1's DM keeps its own task page, query and title", any("secret=abc123" in e.get("url", "") and e.get("task") == "shop" for e in d1.get("recent") or []), urls1)
            r_unknown = cmd(X, "page_text", {"url": "http://127.0.0.1:9/none.html"}, which=2)
            check("a. bot 2's page_text recent list has no page of bot 1's task", r_unknown.get("error") == "unknown_page" and not any(site_a + "/index.html" in u for u in r_unknown.get("recent") or []),
                  r_unknown.get("recent"))
            r_other = cmd(X, "page_text", {"url": secret_a}, which=2)
            check("a. bot 2's page_text of bot 1's task page is unknown_page (no title, no address back)", r_other.get("error") == "unknown_page" and not r_other.get("title"),
                  [r_other.get("error"), r_other.get("title")])
            cmd(A, "close")
            cmd(X, "close", which=2)

        if want("b") and token2:
            reset()
            raw("agent-browser", "do=max-pages", "n=1")
            raw("agent-browser", "do=evict-after", "s=1")
            A, Y = T("ab"), T("yb")
            ra, _ = open_allowing(A, shop_a, "shop", answer="allow-always")
            time.sleep(2.5)
            st = state()
            check("b. setup: bot 1's page is live and evictable, N = 1", entry(st, A).get("live") and entry(st, A).get("evictable"), [entry(st, A).get("live"), entry(st, A).get("evictable")])
            ry, asked = open_allowing(Y, art_b, "two-y", answer="deny", which=2)
            st = state()
            check("b. a never-allowed bot's open asks first; Don't Allow evicts nothing", asked and ry.get("error") == "denied" and entry(st, A).get("live") and not [e for e in st.get("evicted", []) if e.get("key") == key(A)],
                  [asked, ry.get("error"), entry(st, A).get("live"), st.get("evicted")])
            cmd(A, "close")
            raw("agent-browser", "do=max-pages", "n=0")
            raw("agent-browser", "do=evict-after", "s=90")

        if want("c") and a.axe:
            reset()
            raw("chat", "query=" + a.other_chat)
            A, B = T("ac"), T("bc")
            open_allowing(A, shop_a, "shop", answer="allow-always")
            open_allowing(B, shop_b, "news", answer="allow-always")
            time.sleep(1.0)
            cmd(A, "snapshot")
            st = wait_state(lambda st: entry(st, A).get("front") and st.get("chipVisible"), 10)

            def nodes():
                ui = subprocess.run([a.axe, "describe-ui", "--udid", a.udid], capture_output=True, text=True).stdout
                found = []

                def walk(n):
                    found.append(n)
                    for c in n.get("children", []):
                        walk(c)
                for n in json.loads(ui or "[]"):
                    walk(n)
                return found
            chip = next((n for n in nodes() if n.get("AXUniqueId") == "relay-agent-chip"), None)
            check("c. setup: A in front, the chip shown", entry(st, A).get("front") and chip is not None, [entry(st, A).get("front"), bool(chip)])
            if chip:
                f = chip["frame"]
                subprocess.run([a.axe, "touch", "-x", str(int(f["x"] + f["width"] / 2)), "-y", str(int(f["y"] + f["height"] / 2)), "--down", "--up", "--delay", "1.2", "--udid", a.udid], capture_output=True)
                time.sleep(1.2)
                shot("review-c-menu-open.png", "the chip's menu opened while A was in front (touch and hold, AXe)")
                # Another task comes to the front while the menu is open.
                cmd(B, "snapshot")
                st = wait_state(lambda st: entry(st, B).get("front"), 8)
                item = next((n for n in nodes() if str(n.get("AXLabel") or "").startswith("Stop Agent Browser · shop")), None)
                check("c. B came to the front while the menu (opened on A) is up", entry(st, B).get("front") and item is not None, [entry(st, B).get("front"), bool(item)])
                if item:
                    g = item["frame"]
                    subprocess.run([a.axe, "tap", "-x", str(int(g["x"] + g["width"] / 2)), "-y", str(int(g["y"] + g["height"] / 2)), "--udid", a.udid], capture_output=True)
                    time.sleep(1.5)
                    st = state()
                    check("c. the menu's Stop acts on A (the task it was opened on), not on B (the front at the tap)", not entry(st, A) and entry(st, B).get("live"),
                          [[x.get("key") for x in st.get("tasks", [])]])
            cmd(A, "close")
            cmd(B, "close")

        if want("d"):
            reset()
            A, B, C = T("ad"), T("bd"), T("cd")
            open_allowing(A, shop_a, "shop", answer="allow-always")
            open_allowing(B, shop_b, "news", answer="allow-always")
            raw("agent-browser", "do=stop", "task=" + key(A))
            st = state()
            check("d. Stop on A while B lives: the bot is marked", bot in (st.get("stopMarkedBots") or []), st.get("stopMarkedBots"))
            subprocess.run(["xcrun", "simctl", "terminate", a.udid, "org.relaychat.Relay"], capture_output=True)
            time.sleep(2.0)
            subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
            wait_state(lambda st: "tasks" in st, 40)
            raw("agent-browser", "do=frames", "on=1")
            pending = background(lambda: cmd(C, "open", {"url": art_a}, title="after"))
            st = wait_state(lambda st: st.get("consentVisible"), 15)
            check("d. after a relaunch, the stopped bot's next page asks again", st.get("consentVisible"), [st.get("consentVisible"), st.get("askNextTime")])
            if st.get("consentVisible"):
                raw("agent-browser", "do=allow-always")
            pending.join(60)
            cmd(C, "close")

        if want(22) and token2:
            # A lone bot over its share: it opened all N pages while alone and keeps them busy; a second bot's open
            # still gets a page within seconds (its least recently used page beyond N − 1 goes, without the idle rule).
            reset()
            A, B, C, X = T("a22"), T("b22"), T("c22"), T("x22")
            for t, url, title in ((A, shop_a, "one"), (B, shop_b, "two"), (C, art_a, "three")):
                open_allowing(t, url, title, answer="allow-always")
            st = state()
            check("22. setup: the bot alone holds all 3 pages", len([x for x in st.get("tasks", []) if x.get("live") and x.get("bot") == bot]) == 3,
                  [(x.get("task"), x.get("live")) for x in st.get("tasks", [])])
            stop_loop = threading.Event()
            answers = {A: [], B: [], C: []}

            def busy_loop(t):
                while not stop_loop.is_set():
                    r = cmd(t, "snapshot")
                    answers[t].append(r)
                    if r.get("task_closed") == "evicted":
                        return
                    time.sleep(0.2)
            loops = [background(lambda t=t: busy_loop(t)) for t in (A, B, C)]
            time.sleep(3.0)
            sent = time.time()
            rx, asked = open_allowing(X, art_b, "second", answer="allow-always", which=2)
            took = time.time() - sent
            check("22. the second bot's open gets a page within seconds (no busy)", rx.get("ok") and took < 12.0, [rx.get("error"), rx.get("reason"), round(took, 1), asked])
            time.sleep(2.0)
            stop_loop.set()
            for loop in loops:
                loop.join(30)
            st = state()
            live1 = [x.get("task") for x in st.get("tasks", []) if x.get("live") and x.get("bot") == bot]
            evicted = [t for t, rs in answers.items() if any(r.get("task_closed") == "evicted" for r in rs)]
            check("22. the first bot keeps 2 live pages", len(live1) == 2, live1)
            last = answers[evicted[0]][-1] if evicted else {}
            check("22. its evicted task's next command answers no_browser, task_closed evicted, last_url", len(evicted) == 1 and last.get("error") == "no_browser" and last.get("last_url"),
                  [evicted, last.get("error"), last.get("task_closed"), last.get("last_url")])
            others_ok = all(all(r.get("ok") for r in answers[t]) for t in (A, B, C) if t not in evicted)
            check("22. the bot's other two tasks went on undisturbed", others_ok, {t: [r.get("error") for r in answers[t] if not r.get("ok")][:3] for t in (A, B, C)})
            cmd(X, "close", which=2)
            cmd(None, "close", {"all": True})

        if want(23) and token2:
            # A handed-over task page is browsed by the person but stays bot 1's: the address it reaches (a secret in
            # its query) never shows in bot 2's context or page_text.
            reset()
            raw("agent-browser", "do=clear-history")
            A, X = T("a23"), T("x23")
            open_allowing(A, shop_a, "signin", answer="allow-always")
            open_allowing(X, art_b, "other", answer="allow-always", which=2)
            h = cmd(A, "hand_over", {"message": "Please sign in"})
            st = wait_state(lambda st: entry(st, A).get("personHas"), 10)
            check("23. setup: bot 1's page handed over to the person", h.get("ok") and entry(st, A).get("personHas"), [h.get("error"), entry(st, A).get("personHas")])
            secret = f"http://{site_a}/article.html?code=oauth-XYZ-123"
            js(A, f"location.href = {json.dumps(secret)}; return 1")
            time.sleep(3.0)
            ctx1 = (raw("agent-browser", "do=context", "bot=" + bot).get("extra") or {}).get("browsing") or {}
            ctx2 = (raw("agent-browser", "do=context", "bot=" + bot2).get("extra") or {}).get("browsing") or {}
            raw("agent-browser", "do=context", "bot=")
            visits = [v for v in ctx1.get("visits") or [] if "oauth-XYZ" in v.get("url", "")]
            check("23. the person's navigation on the handed-over page is recorded as bot 1's task (driver person)", visits and all(v.get("driver") == "person" and v.get("botId") == bot for v in visits),
                  [(v.get("driver"), v.get("botId"), v.get("task")) for v in visits])
            d2 = json.dumps(ctx2.get("descriptor") or {})
            check("23. bot 2's context (descriptor) carries no part of it: not the page, not recent", "oauth-XYZ" not in d2 and "article.html?code" not in d2 and f"{site_a}/article.html" not in d2,
                  [((ctx2.get("descriptor") or {}).get("page") or {}).get("url"), [e.get("url") for e in (ctx2.get("descriptor") or {}).get("recent") or []]])
            d1 = json.dumps(ctx1.get("descriptor") or {})
            check("23. bot 1's own DM context may show it in full", "oauth-XYZ-123" in d1, ((ctx1.get("descriptor") or {}).get("page") or {}).get("url"))
            leaks = []
            for args in ({}, {"url": secret}):
                r = cmd(X, "page_text", args, which=2)
                if "oauth-XYZ" in json.dumps(r):
                    leaks.append((args, r.get("error"), r.get("url")))
            r_unknown = cmd(X, "page_text", {"url": secret}, which=2)
            check("23. bot 2's page_text: unknown_page for it, and no field carries the secret (with and without url)", not leaks and r_unknown.get("error") == "unknown_page",
                  [leaks, r_unknown.get("error"), r_unknown.get("recent")])
            raw("agent-browser", "do=done", "task=" + key(A))
            time.sleep(1.0)
            cmd(A, "close")
            cmd(X, "close", which=2)

        if want("e"):
            reset()
            A, B = T("ae"), T("be")
            open_allowing(A, shop_a, "shop", answer="allow-always")
            open_allowing(B, shop_b, "news", answer="allow-always")
            load_b = js(B, "window.__smokeLoad = window.__smokeLoad || String(Math.random()); return window.__smokeLoad")
            raw("agent-browser", "do=crash-page", "which=agent", "task=" + key(A))
            time.sleep(3.0)
            rb = cmd(B, "snapshot")
            ra = cmd(A, "snapshot")
            check("e. a crashed page affects only its task: B answers, its page not reloaded", rb.get("ok") and js(B, "return window.__smokeLoad || ''") == load_b, [rb.get("error"), load_b])
            check("e. …and A's next command says page_crashed", ra.get("error") == "page_crashed", [ra.get("error"), (ra.get("outcome") or "")[:120]])
            cmd(A, "close")
            cmd(B, "close")
    finally:
        try:
            reset()
        except Exception:
            pass
        sites.stop()
    return checks, shots


def tasks_cases(a, base, token, step, log):
    """--tasks (docs/relay-agent-tasks.md, "Smoke --tasks", cases 1–11): parallel agent tasks of one bot on the
    person's phone, offscreen. Site A and site B are tools/relay-agent-tasks-sites.py (the test pages on two origins).
      1. two tasks at once on two sites, two threads, interleaved: every result's url and task are its own; each
         page's load marker is unchanged across the run; the view says client_features [tasks]
      2. a slow task does not block: A waits 10 s, B's three commands each answer within 3 s
      3. a randomized interleave: 3 tasks × 30 commands from 3 threads (N raised to 4 for it): every result's url is
         its task's page
      4. the chip lists the tasks: the stack with its count (screenshot), the list (do=task-list on=1, screenshot,
         its rows' accessibility labels)
      5. watching one while another works: A watched, B runs snapshot/type/click and answers, the "more" pill shows;
         a real tap on the pill and on B's row switches, A back without a reload
      6. per-task Stop: B stopped during a wait (its wait and queued command answer stopped), A goes on; B's next
         open and an open under a new task name of the same bot both ask again (the card)
      7. two hand-overs at once: the front card is the older; watching A shows A's request card only; Done on A ends
         only A's (done, the note names A's title, in its thread); B's stays active; Stop on B ends B's
      8. Take over A while B runs: A's commands answer person_in_control, B's run
      9. the cap: N = 3 (per bot 2): A busy, B idle → C's open evicts B (task_closed evicted, last_url), A untouched,
         B's reopen asks nothing; A and C busy → D's open answers busy (counts only); N back to the build's
     10. keep-awake: A and B working hold 2; Stop A: still held; B's gap passes: released
     11. the default task: two commands without a task share one page, not A's or B's
     21. the notification's tap: the response handler (do=notification-open, with the user info the session posts)
         watches the task whose hand-over it names
    Screenshots and index.json go to --shots (default --out)."""
    import importlib.util, random
    tools = os.path.dirname(os.path.abspath(__file__))
    spec = importlib.util.spec_from_file_location("relay_agent_tasks_sites", os.path.join(tools, "relay-agent-tasks-sites.py"))
    sites_module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(sites_module)
    sites = sites_module.TaskSites()
    print("sites:", json.dumps(sites.describe()))
    out = a.shots or a.out
    os.makedirs(out, exist_ok=True)
    checks, shots = [], []
    _, me = http(base, token, "GET", "/api/v4/users/me")
    bot = me.get("id", "")
    run = str(int(time.time()))[-6:]
    A, B, C, D = f"a{run}", f"b{run}", f"c{run}", f"d{run}"
    key = lambda t: f"{bot}/{t}"
    site_a, site_b = f"127.0.0.1:{sites.port_a}", f"127.0.0.1:{sites.port_b}"
    page_a, page_b = sites.shop_a, f"http://{site_b}/index.html"

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": str(detail)[:400]})
        print(("PASS " if ok else "FAIL ") + name + (f" — {str(detail)[:300]}" if detail else ""))
        return ok

    def raw(*args):
        r = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid] + list(args), capture_output=True, text=True)
        try:
            return json.loads(r.stdout)
        except ValueError:
            return {"ok": False, "error": (r.stderr or r.stdout).strip()[:200]}

    def state():
        return remote(a.udid, "state")

    def wait_state(pred, timeout=15.0):
        end = time.time() + timeout
        s = {}
        while time.time() < end:
            s = state()
            if pred(s):
                return s
            time.sleep(0.5)
        return s

    def task_entry(s, t):
        return next((x for x in s.get("tasks", []) if x.get("key") == key(t)), {})

    def shot(name, what, cmd=""):
        path = os.path.join(out, name)
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", path], capture_output=True)
        shots.append({"file": name, "what": what, "when": time.strftime("%Y-%m-%dT%H:%M:%S"), "command": cmd or "xcrun simctl io <udid> screenshot"})
        print("  screenshot:", path)

    def axe(*args):
        return subprocess.run([a.axe, *[str(x) for x in args], "--udid", a.udid], capture_output=True, text=True) if a.axe else None

    def cmd(t, action, args=None, timeout=60, title=None, root_id=None):
        res = command(base, token, a.user, a.channel, action, args, timeout, task=t, title=title, root_id=root_id)
        res.pop("image_base64", None)
        log.append({"task": t, "action": action, "args": args, "result": {k: v for k, v in res.items() if k != "observation"}})
        print(f"  [{t or 'default'}] {action} -> ok={res.get('ok')} err={res.get('error')} task={res.get('task')} ({res.get('_seconds')}s) {(res.get('url') or '')[:60]}")
        return res

    def js(t, code):
        out = raw("agent-browser", "do=js", "which=agent", "task=" + key(t), "code=" + code)
        extra = out.get("extra") or {}
        if extra.get("js") is None:
            print(f"  js on {t}: {out.get('error') or extra.get('jsError')}")
        return extra.get("js")

    def open_allowing(t, url, title=None, answer="allow", args=None):
        """`open` in task t; a permission card that shows meanwhile is answered (`answer`) as the person would. Returns
        (the result, whether a card showed)."""
        pending = background(lambda: cmd(t, "open", dict({"url": url}, **(args or {})), title=title))
        asked = False
        while pending.alive():
            if state().get("consentVisible"):
                asked = True
                raw("agent-browser", "do=" + answer)
            time.sleep(0.7)
        return pending.join(5) or {}, asked

    def marker(t):
        return js(t, "window.__smokeLoad = window.__smokeLoad || String(Math.random()); return window.__smokeLoad")

    try:
        raw("agent-browser", "do=frames", "on=1")
        raw("agent-browser", "do=offscreen", "on=1")
        raw("agent-browser", "do=max-pages", "n=0")
        raw("agent-browser", "do=evict-after", "s=90")
        raw("agent-browser", "do=stop-all")
        raw("agent-browser", "do=forget")
        time.sleep(1.0)

        # 1. Two tasks at once, two sites, interleaved.
        ra, asked = open_allowing(A, page_a, "shop", answer="allow-always")
        check("1. the first page asks (the card), or the bot is always allowed", asked or bot in (state().get("alwaysAllowedBots") or []), asked)
        check("1. open A on site A", ra.get("ok") and site_a in (ra.get("url") or "") and ra.get("task") == A, ra.get("outcome"))
        check("1. the view says the device runs tasks", "tasks" in (ra.get("_client_features") or []) and not ra.get("_task_ignored"), ra.get("_client_features"))
        rb = cmd(B, "open", {"url": page_b}, title="news")
        check("1. open B on site B (no second card: the bot is allowed)", rb.get("ok") and site_b in (rb.get("url") or "") and rb.get("task") == B, rb.get("outcome"))
        load_a, load_b = marker(A), marker(B)
        results = {A: [], B: []}

        def worker(t, n):
            for i in range(n):
                action = ["snapshot", "scroll", "status", "extract"][i % 4]
                args = {"direction": "down"} if action == "scroll" else ({"what": "title"} if action == "extract" else {})
                results[t].append(cmd(t, action, args))
        threads = [background(lambda: worker(A, 6)), background(lambda: worker(B, 6))]
        for h in threads:
            h.join(240)
        wrong = [(t, r.get("task"), r.get("url")) for t, rs in results.items() for r in rs if r.get("task") != t or (site_a if t == A else site_b) not in (r.get("url") or "") or not r.get("ok")]
        check("1. every result's task and url are its own (12 interleaved commands)", not wrong and len(results[A]) == 6 and len(results[B]) == 6, wrong[:3])
        check("1. neither page reloaded (the load marker)", marker(A) == load_a and marker(B) == load_b and load_a and load_b, f"{load_a} {load_b}")

        # 2. A slow task does not block.
        slow = background(lambda: cmd(A, "wait", {"seconds": 10}, timeout=40))
        time.sleep(1.0)
        times = []
        for action in ("snapshot", "scroll", "snapshot"):
            r = cmd(B, action, {"direction": "down"} if action == "scroll" else {})
            times.append((r.get("ok"), r.get("_seconds")))
        rs = slow.join(40) or {}
        check("2. B's three commands answer within 3 s each while A waits 10 s", all(ok and sec <= 3.0 for ok, sec in times), times)
        check("2. A's wait ends ok", rs.get("ok") and rs.get("task") == A, rs.get("outcome"))

        # 3. A randomized interleave: 3 tasks × 30 commands.
        raw("agent-browser", "do=max-pages", "n=4")
        page_c = f"http://{site_a}/article.html"
        rc = cmd(C, "open", {"url": page_c}, title="reading")
        check("3. open C (site A's article)", rc.get("ok"), rc.get("outcome"))
        pages = {A: f"{site_a}/index.html", B: f"{site_b}/index.html", C: f"{site_a}/article.html"}
        got = {A: [], B: [], C: []}

        def random_worker(t):
            rng = random.Random(hash(t))
            for i in range(30):
                action = rng.choice(["snapshot", "scroll", "status", "extract", "snapshot"])
                args = {"direction": rng.choice(["down", "up"])} if action == "scroll" else ({"what": "title"} if action == "extract" else {})
                time.sleep(rng.random() * 0.3)
                got[t].append(cmd(t, action, args))
        hs = [background(lambda t=t: random_worker(t)) for t in (A, B, C)]
        for h in hs:
            h.join(600)
        bad = [(t, r.get("url"), r.get("error")) for t, rs in got.items() for r in rs if pages[t] not in (r.get("url") or "") or r.get("task") != t]
        check("3. 90 random commands from 3 threads: every result's url is its task's page", not bad and sum(len(v) for v in got.values()) == 90, bad[:4])
        cmd(C, "close")
        raw("agent-browser", "do=max-pages", "n=0")

        # 4. The chip lists the tasks.
        raw("chat", "query=" + a.other_chat)
        time.sleep(2.0)
        s = wait_state(lambda s: s.get("chipVisible"), 10)
        shot("tasks-01-stack.png", "the chip as a stack: two tasks of the smoke bot (shop, news), the count 2")
        check("4. the chip stacks two tasks", "2 agent tasks" in (s.get("presence") or ""), (s.get("presence") or "")[:200])
        s = raw("agent-browser", "do=task-list", "on=1").get("extra") or {}
        time.sleep(1.0)
        shot("tasks-02-list.png", "the task list (do=task-list on=1): a row per task, Stop all", "relay-remote agent-browser do=task-list on=1")
        listing = s.get("taskList", "")
        check("4. the list has a row per task with title and site", "shop" in listing and "news" in listing and site_a.split(":")[0] in listing, listing[:300])
        if a.axe:
            ui = subprocess.run([a.axe, "describe-ui", "--udid", a.udid], capture_output=True, text=True).stdout
            labels = []

            def walk(n):
                if str(n.get("AXUniqueId") or "").startswith("relay-agent-task-row-") and "-row-menu-" not in str(n.get("AXUniqueId")):
                    labels.append(n.get("AXLabel"))
                for c in n.get("children", []):
                    walk(c)
            for n in json.loads(ui or "[]"):
                walk(n)
            check("4. rows' VoiceOver labels name the bot, the task, the state and the site", len(labels) >= 2 and all(" · " in (l or "") and " on " in (l or "") for l in labels), labels)
        raw("agent-browser", "do=task-list", "on=0")

        # 5. Watching one while another works.
        raw("agent-browser", "do=watch", "task=" + key(A))
        s = wait_state(lambda s: task_entry(s, A).get("watched"), 10)
        check("5. A is watched", task_entry(s, A).get("watched"), task_entry(s, A))
        r1 = cmd(B, "snapshot", {"full": True})
        field = find(r1.get("observation"), "search products") or find(r1.get("observation"), "type=search")
        r2 = cmd(B, "type", {"index": field, "text": "mug", "submit": True}) if field is not None else {"ok": False}
        add = find(r2.get("observation"), "add to cart")
        r3 = cmd(B, "click", {"index": add}) if add is not None else {"ok": False}
        check("5. B runs snapshot/type/click while A is watched", r1.get("ok") and r2.get("ok") and r3.get("ok"), [r2.get("outcome"), r3.get("outcome")])
        s = state()
        check("5. the \"more\" pill shows while A is watched", "1 more" in (s.get("morePill") or ""), s.get("morePill"))
        shot("tasks-03-watching-more-pill.png", "A watched (the shop), the \"1 more\" pill under the browser's header for B")
        if a.axe:
            # The pill covers no control: the header's trailing button (⋯) still opens its menu with the pill up.
            def elements():
                ui = subprocess.run([a.axe, "describe-ui", "--udid", a.udid], capture_output=True, text=True).stdout
                found = []

                def walk(n):
                    found.append(n)
                    for c in n.get("children", []):
                        walk(c)
                for n in json.loads(ui or "[]"):
                    walk(n)
                return found
            nodes = elements()
            pill = next((n for n in nodes if n.get("AXUniqueId") == "relay-agent-more-pill"), None)
            frame = (pill or {}).get("frame") or {}
            buttons = [n for n in nodes if n.get("type") == "Button" and (n.get("frame") or {}).get("y", 999) + (n.get("frame") or {}).get("height", 0) <= frame.get("y", 0) + 1
                       and (n.get("frame") or {}).get("y", 0) > 40 and (n.get("frame") or {}).get("x", 0) > 200]
            header = max(buttons, key=lambda n: n["frame"]["x"]) if buttons else None
            check("5. the pill sits below the header, clear of its buttons", pill and header and header["frame"]["y"] + header["frame"]["height"] <= frame.get("y", 0),
                  {"pill": frame, "header_button": header and {"label": header.get("AXLabel"), "frame": header.get("frame")}})
            if header:
                before = {str(n.get("AXLabel")) for n in nodes}
                hf = header["frame"]
                axe("tap", "-x", int(hf["x"] + hf["width"] / 2), "-y", int(hf["y"] + hf["height"] / 2))
                time.sleep(1.2)
                shot("tasks-03b-header-menu-with-pill.png", "the header's trailing button tapped (AXe) with the pill up: its menu opens")
                added = sorted({str(n.get("AXLabel")) for n in elements()} - before)
                check("5. an AXe tap on the header's trailing button opens its menu with the pill up", len(added) >= 2, added[:8])
                # The menu's own dismiss region (VoiceOver's "Dismiss Context Menu").
                dismiss = next((n for n in elements() if n.get("AXLabel") == "Dismiss Context Menu"), None)
                df = (dismiss or {}).get("frame") or {"x": 0, "y": 300, "width": 40, "height": 40}
                axe("tap", "-x", int(df["x"] + min(df["width"], 40) / 2), "-y", int(df["y"] + df["height"] - 20))
                time.sleep(1.0)
        if a.axe:
            axe("tap", "--id", "relay-agent-more-pill")
            time.sleep(1.2)
            shot("tasks-04-list-from-pill.png", "the list opened by a real tap on the pill", "axe tap --id relay-agent-more-pill")
            axe("tap", "--id", "relay-agent-task-row-" + key(B))
        else:
            raw("agent-browser", "do=watch", "task=" + key(B))
        s = wait_state(lambda s: task_entry(s, B).get("watched"), 10)
        check("5. picking B switches: B watched, A back on the stage", task_entry(s, B).get("watched") and task_entry(s, A).get("stage") == "offscreen", [task_entry(s, A).get("stage"), task_entry(s, B).get("stage")])
        check("5. A was not reloaded by the switch", marker(A) == load_a, marker(A))
        shot("tasks-05-watching-b.png", "B watched after the switch")
        raw("agent-browser", "do=unwatch")
        time.sleep(1.5)

        # 6. Per-task Stop.
        long_b = background(lambda: cmd(B, "wait", {"seconds": 12}, timeout=40))
        wait_state(lambda s: task_entry(s, B).get("running") == "wait", 10)
        queued_b = background(lambda: cmd(B, "snapshot"))
        time.sleep(1.0)
        raw("agent-browser", "do=stop", "task=" + key(B))
        rw, rq = long_b.join(40) or {}, queued_b.join(40) or {}
        check("6. Stop on B: its wait and its queued command answer stopped", rw.get("error") == "stopped" and rq.get("error") == "stopped", [rw.get("error"), rq.get("error")])
        ra2 = cmd(A, "snapshot")
        check("6. A goes on", ra2.get("ok") and ra2.get("task") == A, ra2.get("outcome"))
        reopen = background(lambda: cmd(B, "open", {"url": page_b}))
        s = wait_state(lambda s: s.get("consentVisible"), 15)
        check("6. B's next open asks again (the bot is marked)", s.get("consentVisible") and bot in (s.get("stopMarkedBots") or []), s.get("consentPrompt", "")[:100])
        shot("tasks-06-ask-again.png", "after Stop on B: B's next open asks again although the bot is always allowed")
        raw("agent-browser", "do=deny")
        check("6. denied", (reopen.join(30) or {}).get("error") == "denied")
        other = background(lambda: cmd(f"e{run}", "open", {"url": page_b}))
        s = wait_state(lambda s: s.get("consentVisible"), 15)
        check("6. an open under a new task name of the same bot asks too", s.get("consentVisible"), s.get("consentPrompt", "")[:100])
        raw("agent-browser", "do=allow")
        ro = other.join(30) or {}
        check("6. allowed: the new task's page opens", ro.get("ok"), ro.get("outcome"))
        cmd(f"e{run}", "close")
        rb2 = cmd(B, "open", {"url": page_b}, title="news")
        check("6. B opens again without asking (Allow cleared the mark)", rb2.get("ok"), rb2.get("outcome"))

        # 7. Two hand-overs at once.
        _, root_a = http(base, token, "POST", "/api/v4/posts", {"channel_id": a.channel, "message": f"smoke tasks thread A {run}"})
        _, root_b = http(base, token, "POST", "/api/v4/posts", {"channel_id": a.channel, "message": f"smoke tasks thread B {run}"})
        ha = cmd(A, "hand_over", {"reason": "check A", "message": "Please look at the shop (A)"}, title="shop", root_id=root_a.get("id"))
        time.sleep(1.0)
        hb = cmd(B, "hand_over", {"reason": "check B", "message": "Please look at the news (B)"}, title="news", root_id=root_b.get("id"))
        s = state()
        check("7. both handed over", ha.get("ok") and hb.get("ok") and task_entry(s, A).get("handOverId") and task_entry(s, B).get("handOverId"), [ha.get("outcome"), hb.get("outcome")])
        check("7. the front card is the older request (A)", task_entry(s, A).get("front"), [task_entry(s, A).get("front"), task_entry(s, B).get("front")])
        shot("tasks-07-two-handovers.png", "two hand-overs: the chip in front names A (the older), the count accented")
        raw("agent-browser", "do=watch", "task=" + key(A))
        s = wait_state(lambda s: task_entry(s, A).get("requestCard"), 10)
        check("7. watching A shows A's request card only", "(A)" in task_entry(s, A).get("requestCard", "") and not task_entry(s, B).get("requestCard"), task_entry(s, A).get("requestCard", "")[:100])
        shot("tasks-08-request-card-a.png", "A watched: A's request card")
        raw("agent-browser", "do=done", "task=" + key(A))
        time.sleep(2.0)
        _, view_a = http(base, token, "GET", PLUGIN + f"/v2/handovers/{ha.get('handover_id') or ha.get('_id')}")
        _, view_b = http(base, token, "GET", PLUGIN + f"/v2/handovers/{hb.get('handover_id') or hb.get('_id')}")
        check("7. Done on A ends only A's hand-over", view_a.get("state") == "done" and view_b.get("state") in ("active", "waiting", "pending", ""), [view_a.get("state"), view_b.get("state")])
        _, thread = http(base, token, "GET", f"/api/v4/posts/{root_a.get('id')}/thread")
        notes = [p.get("message", "") for p in (thread.get("posts") or {}).values() if p.get("id") != root_a.get("id")]
        check("7. the note names A's title, in A's thread", any("shop" in n for n in notes), notes[-2:])
        raw("agent-browser", "do=unwatch")
        time.sleep(1.5)
        raw("agent-browser", "do=stop", "task=" + key(B))
        time.sleep(2.0)
        _, view_b = http(base, token, "GET", PLUGIN + f"/v2/handovers/{hb.get('handover_id') or hb.get('_id')}")
        check("7. Stop on B ends B's hand-over", view_b.get("state") == "stopped", view_b.get("state"))
        # B was stopped while A lives: the bot is marked, so B's page asks again; carol allows.
        rb3, _ = open_allowing(B, page_b, "news")
        check("7. B opens again after its Stop (asked, allowed)", rb3.get("ok"), rb3.get("outcome"))

        # 8. Take over A while B runs.
        raw("agent-browser", "do=takeover", "task=" + key(A))
        r_a = cmd(A, "snapshot")
        r_b = cmd(B, "snapshot")
        check("8. Take over A: A answers person_in_control, B runs", r_a.get("error") == "person_in_control" and r_b.get("ok"), [r_a.get("error"), r_b.get("ok")])
        raw("agent-browser", "do=giveback", "task=" + key(A))
        cmd(A, "snapshot")

        # 9. The cap and eviction (N = 2: the bot is alone, so it may use both; docs/relay-agent-tasks.md).
        raw("agent-browser", "do=max-pages", "n=2")
        raw("agent-browser", "do=evict-after", "s=1")
        busy_a = background(lambda: cmd(A, "wait", {"seconds": 15}, timeout=40))
        wait_state(lambda s: task_entry(s, A).get("running") == "wait", 10)
        time.sleep(1.5)
        url_b = state()
        rc = cmd(C, "open", {"url": f"http://{site_a}/article.html"}, title="reading")
        s = state()
        check("9. C's open evicts B (idle), not A (busy)", rc.get("ok") and not task_entry(s, B) and task_entry(s, A).get("live"), [rc.get("error"), [t.get("key") for t in s.get("tasks", [])]])
        shot("tasks-09-evicted.png", "B evicted to make room: the chip says so for 4 s")
        check("9. the person is told (the toast)", "Closed" in (s.get("presence") or ""), (s.get("presence") or "")[:200])
        rbs = cmd(B, "snapshot")
        check("9. B's next command: no_browser, task_closed evicted, last_url", rbs.get("error") == "no_browser" and rbs.get("task_closed") == "evicted" and site_b in (rbs.get("last_url") or ""), [rbs.get("error"), rbs.get("task_closed"), rbs.get("last_url")])
        busy_c = background(lambda: cmd(C, "wait", {"seconds": 10}, timeout=40))
        wait_state(lambda s: task_entry(s, C).get("running") == "wait", 10)
        rd = cmd(D, "open", {"url": page_b})
        text = json.dumps({k: v for k, v in rd.items() if not k.startswith("_")})
        check("9. A and C busy: D's open answers busy, bot_limit (the bot alone holds every page), counts only", rd.get("error") == "busy" and rd.get("reason") == "bot_limit" and rd.get("your_pages") == 2 and "Smoke" not in text and site_a not in text, text[:300])
        busy_a.join(40)
        busy_c.join(40)
        time.sleep(1.5)
        reopen_b = background(lambda: cmd(B, "open", {"url": page_b}, title="news"))
        s = wait_state(lambda s: s.get("consentVisible"), 4)
        rr = reopen_b.join(40) or {}
        check("9. B's reopen (an older task idle, so evicted) asks nothing: the permission outlived the eviction", rr.get("ok") and not s.get("consentVisible"), [rr.get("error"), s.get("consentVisible")])
        raw("agent-browser", "do=max-pages", "n=0")
        raw("agent-browser", "do=evict-after", "s=90")
        s = state()
        check("9. N back to the build's", s.get("maxLivePages") == s.get("maxLivePagesBuild") == 3, s.get("maxLivePages"))
        # A bot alone may use all N: three pages of the smoke bot at the build's N.
        r3, _ = open_allowing(D, page_b, "third")
        s = state()
        check("9. a bot alone opens all N (3) pages", r3.get("ok") and len([x for x in s.get("tasks", []) if x.get("live") and x.get("bot") == bot]) == 3, [r3.get("error"), r3.get("reason")])
        cmd(D, "close")

        # 10. Keep-awake counting (first, the previous case's holds clear: they end after the short gap).
        raw("agent-browser", "do=keep-awake-gap", "s=4")
        wait_state(lambda s: not s.get("keepAwakeHolds"), 12)
        live = [x.get("task") for x in state().get("tasks", []) if x.get("live")]
        ta, tb = (live + [A, B])[:2]
        wa = background(lambda: cmd(ta, "wait", {"seconds": 5}, timeout=30))
        wb = background(lambda: cmd(tb, "wait", {"seconds": 5}, timeout=30))
        s = wait_state(lambda s: s.get("keepAwakeHolds") == 2, 10)
        check("10. two tasks working hold 2", s.get("keepAwakeHolds") == 2, s.get("keepAwakeHolds"))
        raw("agent-browser", "do=stop", "task=" + key(ta))
        s = state()
        check("10. Stop on one: still held by the other", s.get("keepAwakeHolds") == 1 and (s.get("keepAwake") or {}).get("held"), [s.get("keepAwakeHolds"), (s.get("keepAwake") or {}).get("held")])
        wa.join(30)
        wb.join(30)
        s = wait_state(lambda s: not (s.get("keepAwake") or {}).get("held"), 15)
        check("10. after the other's gap: released", not (s.get("keepAwake") or {}).get("held"), (s.get("keepAwake") or {}).get("holds"))
        raw("agent-browser", "do=keep-awake-gap", "s=180")

        # 11. The default task.
        raw("agent-browser", "do=stop-all")
        raw("agent-browser", "do=allow-always")
        time.sleep(1.0)
        rt, _ = open_allowing(A, page_a, "shop", answer="allow-always")
        d1, _ = open_allowing(None, f"http://{site_b}/article.html", answer="allow-always")
        d2 = cmd(None, "status")
        s = state()
        check("11. two commands without a task share one page (the bot's default task), not A's",
              d1.get("ok") and d2.get("ok") and "task" not in d1 and "task" not in d2 and (d1.get("url") or "x") == (d2.get("url") or "y") and site_b in (d2.get("url") or "")
              and task_entry(s, "") and task_entry(s, A).get("url", "").find(site_a) >= 0, [d1.get("url"), d2.get("url"), [t.get("key") for t in s.get("tasks", [])]])
        shot("tasks-10-default-and-a.png", "the default task and A: two pages, the chip's stack")

        # 21 (the design's notification tap, without the system's banner): A hands over unwatched; the response
        # handler Relay's notification delegate calls, with the user info the session posts, watches A.
        hn = cmd(A, "hand_over", {"reason": "check", "message": "Please look at the shop (notification)"}, title="shop")
        s = wait_state(lambda s: task_entry(s, A).get("attention"), 10)
        check("21. A's hand-over unwatched: attention on A", hn.get("ok") and task_entry(s, A).get("attention"), task_entry(s, A))
        raw("agent-browser", "do=notification-open", "task=" + key(A))
        s = wait_state(lambda s: task_entry(s, A).get("watched"), 10)
        check("21. the notification's tap watches A, with its request card", task_entry(s, A).get("watched") and "(notification)" in task_entry(s, A).get("requestCard", ""), [task_entry(s, A).get("stage"), task_entry(s, A).get("requestCard", "")[:80]])
        shot("tasks-11-notification-watch.png", "after the notification's tap (do=notification-open): A watched with its request card")
        raw("agent-browser", "do=done", "task=" + key(A))
        raw("agent-browser", "do=unwatch")
    finally:
        for t in (A, B, C, D, f"e{run}"):
            command(base, token, a.user, a.channel, "close", {}, 20, task=t)
        command(base, token, a.user, a.channel, "close", {}, 20)
        raw("agent-browser", "do=max-pages", "n=0")
        raw("agent-browser", "do=evict-after", "s=90")
        raw("agent-browser", "do=keep-awake-gap", "s=180")
        sites.stop()
        with open(os.path.join(out, "index.json"), "w") as f:
            json.dump(shots, f, indent=1)
        with open(os.path.join(out, "tasks-checks.json"), "w") as f:
            json.dump(checks, f, indent=1)
    if not a.tasks_basic_only:
        more, more_shots = tasks_review_cases(a, base, token, log, [])
        checks += more
        shots += more_shots
        with open(os.path.join(out, "index.json"), "w") as f:
            json.dump(shots, f, indent=1)
        with open(os.path.join(out, "tasks-checks.json"), "w") as f:
            json.dump(checks, f, indent=1)
    report(a, log, [(c["check"], c["ok"]) for c in checks], "tasks")


def report(a, log, checks, name):
    json.dump(log, open(os.path.join(a.out, name + "-log.json"), "w"), indent=1, ensure_ascii=False)
    print("\nlog:", os.path.join(a.out, name + "-log.json"))
    print("\n--- checks")
    for label, ok in checks:
        print(("  PASS " if ok else "  FAIL ") + label)
    bad = [label for label, ok in checks if not ok]
    print("RESULT:", "all %s cases as expected" % name if not bad else "unexpected: " + ", ".join(bad))
    sys.exit(1 if bad else 0)


def extras_cases(a, step, log):
    checks = []

    def check(label, ok):
        checks.append((label, bool(ok)))
        print(("  PASS " if ok else "  FAIL ") + label)

    def axe(*args):
        subprocess.run([a.axe, *args, "--udid", a.udid], capture_output=True)

    base, token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
    r = step("open", {"url": a.page}, timeout=120)
    if not r.get("ok"):
        sys.exit(1)

    # 1. Rich text editors. Indexes come from the latest result, so the page is read again before each.
    editors = {"quill": ("Write your review", "Five stars. The mug keeps tea hot.", "Review: "),
               "notes": (">Notes<", "Gift for a friend", "Notes: "),
               "strict": ("Strict editor", "Strict editors need execCommand", "Strict: ")}
    for name, (needle, text, mirror) in editors.items():
        index = find(step("snapshot", {"full": True}).get("observation"), needle)
        r = step("type", {"index": index, "text": text})
        check(f"type into the {name} editor [{index}]: ok", r.get("ok"))
        if name == "strict":
            check("the strict editor took the text through the editing commands", "editing commands" in (r.get("outcome") or ""))
    page = step("extract").get("outcome") or ""
    for name, (needle, text, mirror) in editors.items():
        check(f"the page shows {mirror}{text}", (mirror + text) in page)
    full = step("snapshot", {"full": True}).get("observation") or ""
    check("the observation shows the editors' text as their values",
          'value="Five stars. The mug keeps tea hot."' in full and 'value="Gift for a friend"' in full)

    # 2. A menu that opens only on hover.
    menu = find(full, "Categories")
    r = step("hover", {"index": menu})
    teapots = find(r.get("observation"), "Teapots")
    if teapots is None and r.get("ok"):
        # Browser v2: the page is shorter by the agent's docked panel, so the opened menu can end below the viewport.
        teapots = find(step("snapshot", {"full": True}).get("observation"), "Teapots")
    check("hover opened the menu (Teapots listed)", r.get("ok") and teapots is not None)
    if teapots is not None:
        r = step("click", {"index": teapots})
        check("clicking Teapots picked it", "Picked: Teapots" in (r.get("observation") or "") and "#picked-teapots" in (r.get("url") or ""))

    # 3. The carousel: on screen, then sideways.
    full = step("snapshot", {"full": True}).get("observation")
    first = find(full, "View Blue mug")
    r = step("scroll_to", {"index": first})
    check("Card 6 is off screen before scrolling", "Copper kettle" not in visible_text(r.get("observation")))
    check("the observation names the sideways carousel", "SIDEWAYS:" in (r.get("observation") or ""))
    seen, kettle = False, None
    for _ in range(5):
        r = step("scroll", {"direction": "right"})
        seen = seen or "Card 6: Copper kettle" in visible_text(r.get("observation"))
        kettle = find(r.get("observation"), "View Copper kettle")
        if kettle is not None:
            break
    check("scroll right brought Card 6 (Copper kettle) on screen", seen and kettle is not None)
    if kettle is not None:
        r = step("click", {"index": kettle})
        check("the revealed card's button works", "Viewed: Copper kettle" in (r.get("observation") or ""))
        r = step("scroll", {"direction": "left", "index": find(r.get("observation"), "View Copper kettle")})
        check("scroll left with an index moved the carousel", r.get("ok") and "Featured products" in (r.get("outcome") or ""))

    # 4. Take over while a command runs; the cover's hint.
    # Long enough for the checks, screenshots and the tap below to happen while it still runs.
    running = background(lambda: step("wait", {"seconds": 15}, timeout=60))
    time.sleep(2.0)
    state = remote(a.udid, "state")
    if state.get("stage") == "offscreen":
        # Offscreen (docs/relay-agent-offscreen.md): the person watches the page first (the chip's tap); the cover
        # and the bar are on it there.
        state = remote(a.udid, "watch")
        time.sleep(1.5)
        state = remote(a.udid, "state")
    check("the cover is up while a command runs", state.get("coverVisible"))
    check("the bar offers Take over while the agent drives", "[Take over]" in state.get("bar", ""))
    screenshot(a.udid, os.path.join(a.out, "take-over-bar.png"))
    if a.axe:
        # Browser v2 (docs/relay-browser-v2.md, D4): a tap on the covered page pauses the agent, as Take over does.
        axe("tap", "-x", "200", "-y", "420")
        time.sleep(0.6)
        state = remote(a.udid, "state")
        screenshot(a.udid, os.path.join(a.out, "cover-tap-pause.png"))
        check("a tap on the covered page pauses the agent (the person has it)", state.get("takenOver"))
    else:
        state = remote(a.udid, "takeover")
    check("Take over: the bar says You have the page", state.get("takenOver") and "You have the page" in state.get("bar", ""))
    r = running.join(30)
    state = remote(a.udid, "state")
    check("Take over removes the cover once the command returned", not state.get("coverVisible"))
    check("the running wait ended early and says the person took over",
          "the person took the page over" in (r.get("outcome") or "") and r.get("taken_over") is True)
    # Contract v2: a command sent while the person has the page is refused at once, naming that time; Give back
    # ends it (the plugin records the end and posts a note), and the next result says how long they had it.
    r = step("snapshot", {}, timeout=60)
    # Browser v2 (docs/relay-browser-v2.md, review 6): after a pause by a tap the command waits up to 15 s for
    # «Resume» before the refusal; after the Take over button it is refused at once.
    limit = 20 if a.axe else 5
    check("a command while the person has the page is refused (person_in_control; held ≤15 s after a tap)",
          r.get("error") == "person_in_control" and r["_seconds"] < limit and r.get("handover_kind") == "take_over")
    handover = r.get("handover_id") or "missing"
    status, view = http(base, token, "GET", PLUGIN + f"/v2/handovers/{handover}")
    check("the refusal started a take-over record (active)", status == 202 and view.get("state") == "active")
    state = remote(a.udid, "state")
    screenshot(a.udid, os.path.join(a.out, "you-have-the-page-bar.png"))
    check("the bar counts the refused command", "asked 1 time" in state.get("bar", "") or "спрашивал 1 раз" in state.get("bar", ""))
    remote(a.udid, "giveback")
    status, view = http(base, token, "GET", PLUGIN + f"/v2/handovers/{handover}?wait=10")
    check("Give back ends the take-over (done)", status == 200 and view.get("state") == "done")
    r = step("snapshot", {})
    check("the next command after Give back carries the note and a fresh page",
          (r.get("outcome") or "").startswith("The person took the page for") and r.get("observation")
          and r.get("person_had_page_s") is not None)

    # 5. Give back after a Take over without refused commands tells the bot nothing.
    since = int(time.time() * 1000)
    check("Take over again", remote(a.udid, "takeover").get("takenOver"))
    remote(a.udid, "giveback")
    time.sleep(2.0)
    check("Give back without refused commands posts nothing", not channel_posts(base, token, a.channel, since))
    r = step("status")
    check("the next command after Give back carries the note", (r.get("outcome") or "").startswith("The person took the page for"))
    if not a.keep_open:
        step("close")
    report(a, log, checks, "extras")


def permission_cases(a, base, token, step, log):
    """Always Allow: kept across close and relaunch; Stop asks again; Stop and Forget drops it."""
    checks = []
    bot = json.loads(urllib.request.urlopen(urllib.request.Request(base.rstrip("/") + "/api/v4/users/me",
                     headers={"Authorization": "Bearer " + token}), timeout=20).read())["id"]

    def check(label, ok):
        checks.append((label, bool(ok)))
        print(("  PASS " if ok else "  FAIL ") + label)

    def axe(*args):
        subprocess.run([a.axe, *args, "--udid", a.udid], capture_output=True)

    def element(label, prefix=False):
        out = subprocess.run([a.axe, "describe-ui", "--udid", a.udid], capture_output=True, text=True).stdout
        found = []

        def walk(n):
            text = n.get("AXLabel") or ""
            if text == label or (prefix and text.startswith(label)):
                found.append(n["frame"])
            for c in n.get("children", []):
                walk(c)
        for n in json.loads(out or "[]"):
            walk(n)
        return found[0] if found else None

    def open_page(answer=None, shots=None):
        """open; with `answer` the prompt must show and gets that answer, without it no prompt may show."""
        pending = background(lambda: step("open", {"url": a.page}, timeout=60))
        prompted = False
        for _ in range(40):
            state = remote(a.udid, "state")
            if state.get("consentVisible"):
                prompted = True
                time.sleep(0.8)
                if shots:
                    screenshot(a.udid, os.path.join(a.out, shots + ".png"))
                if answer == "allow-always" and a.axe:
                    frame = element("Allow")
                    axe("touch", "-x", str(frame["x"] + frame["width"] / 2), "-y", str(frame["y"] + frame["height"] / 2),
                        "--down", "--up", "--delay", "1.2")
                    time.sleep(1.0)
                    if shots:
                        screenshot(a.udid, os.path.join(a.out, shots + "-menu.png"))
                    frame = element("Always Allow ", prefix=True)
                    if frame:
                        axe("tap", "-x", str(frame["x"] + frame["width"] / 2), "-y", str(frame["y"] + frame["height"] / 2))
                    else:
                        remote(a.udid, answer)
                else:
                    remote(a.udid, answer or "deny")
                break
            if not pending.alive():
                break
            time.sleep(0.5)
        return prompted, pending.join(60)

    def saved():
        return remote(a.udid, "state").get("alwaysAllowedBots", [])

    remote(a.udid, "forget")
    prompted, r = open_page("allow-always", shots="consent-prompt")
    check("1. the first open asks; Always Allow lets it run", prompted and r.get("ok"))
    check("   the bot is saved", bot in saved())
    step("close")
    prompted, r = open_page()
    check("2. after close, open runs without a prompt", not prompted and r.get("ok"))
    # Fully trusted: its code runs without the sheet, on every site the server allows.
    for url in (a.page, a.page.replace("127.0.0.1", "localhost")):
        step("navigate", {"url": url}, timeout=60)
        r = step("eval", {"purpose": "Read the title as a trusted bot", "code": "return document.title;"}, timeout=20)
        state = remote(a.udid, "state")
        check(f"   an always-allowed bot's eval runs without a sheet on {url.split('/')[2]}",
              r.get("ok") and r.get("approval") == "trusted" and not state.get("evalPromptVisible"))
        check(f"   the bar says it runs its own code ({url.split('/')[2]})", "Always allowed to run code on" in state.get("bar", ""))
        screenshot(a.udid, os.path.join(a.out, "trusted-bar-%s.png" % url.split('/')[2].split(':')[0]))
    step("navigate", {"url": a.page}, timeout=60)
    subprocess.run(["xcrun", "simctl", "terminate", a.udid, "org.relaychat.Relay"], capture_output=True)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
    time.sleep(10)
    check("   the saved permission survived the relaunch", bot in saved())
    prompted, r = open_page()
    check("3. after an app relaunch, open runs without a prompt", not prompted and r.get("ok"))
    remote(a.udid, "stop")
    prompted, r = open_page("allow")
    state = remote(a.udid, "state")
    check("4. after Stop, the next command asks again", prompted and r.get("ok"))
    check("   Allow keeps the saved permission and ends ask-next-time", bot in state.get("alwaysAllowedBots", []) and bot not in state.get("askNextTime", []))
    if a.axe:
        frame = element("Stop")
        if frame is None:
            # Offscreen (docs/relay-agent-offscreen.md): the page is on the stage; Stop is on the chip's touch-and-hold
            # menu, with Stop and Forget Permission.
            out = subprocess.run([a.axe, "describe-ui", "--udid", a.udid], capture_output=True, text=True).stdout
            chips = []

            def walk_ids(n):
                if n.get("AXUniqueId") == "relay-agent-chip":
                    chips.append(n["frame"])
                for c in n.get("children", []):
                    walk_ids(c)
            for n in json.loads(out or "[]"):
                walk_ids(n)
            frame = chips[0] if chips else None
        axe("touch", "-x", str(frame["x"] + frame["width"] / 2), "-y", str(frame["y"] + frame["height"] / 2), "--down", "--up", "--delay", "1.2")
        time.sleep(1.0)
        screenshot(a.udid, os.path.join(a.out, "stop-menu.png"))
        frame = element("Stop and Forget Permission")
        if frame:
            axe("tap", "-x", str(frame["x"] + frame["width"] / 2), "-y", str(frame["y"] + frame["height"] / 2))
            time.sleep(1.0)
        else:
            print("  (no Stop and Forget Permission menu item found; using the debug remote)")
            remote(a.udid, "forget")
    else:
        remote(a.udid, "forget")
    check("5. Stop and Forget empties the saved list", saved() == [])
    prompted, r = open_page("allow")
    check("   then the next command asks again", prompted and r.get("ok"))
    if not a.keep_open:
        step("close")
    report(a, log, checks, "permissions")


def durability_cases(a, base, token, step, log):
    """Contract v2 on the device: the reworded consent, the non-blocking hand-over, a refusal during Take over, a
    forced WebSocket reconnect mid-command, a bot that went away and then cancels, a cancelled queued command, the
    watchdog across a trip to the background, and app relaunches mid-command (app_restarted, app_lost)."""
    checks = []
    shots = a.shots or a.out
    os.makedirs(shots, exist_ok=True)
    bundle = "org.relaychat.Relay"

    def check(label, ok):
        checks.append((label, bool(ok)))
        print(("  PASS " if ok else "  FAIL ") + label)

    def shot(name):
        screenshot(a.udid, os.path.join(shots, name))

    def wait_for(predicate, seconds=20.0):
        end = time.time() + seconds
        while time.time() < end:
            state = remote(a.udid, "state")
            if predicate(state):
                return state
            time.sleep(0.5)
        return remote(a.udid, "state")

    def handover(hid, wait=0):
        return http(base, token, "GET", PLUGIN + f"/v2/handovers/{hid}?wait={wait}")

    def relaunch():
        subprocess.run(["xcrun", "simctl", "terminate", a.udid, bundle], capture_output=True)
        time.sleep(1.0)
        subprocess.run(["xcrun", "simctl", "launch", a.udid, bundle], capture_output=True)

    def open_with_answer(answer, shot_name=None, check_text=False):
        pending = background(lambda: step("open", {"url": a.page}, timeout=90))
        state = wait_for(lambda st: st.get("consentVisible") or not pending.alive(), 30)
        if state.get("consentVisible"):
            time.sleep(0.8)
            if shot_name:
                shot(shot_name)
            if check_text:
                prompt = state.get("consentPrompt", "")
                check("1. the consent prompt says page reads leave out password fields",
                      "Its page reads leave out what you type into password fields" in prompt)
                check("   and no longer says the bot never sees what is typed into them", "never sees" not in prompt)
            remote(a.udid, answer)
        return pending.join(90)

    # 1. The consent prompt's text (Stop makes the next command ask: the bot must be driving for Stop to stop it),
    # answered with Always Allow.
    r = open_with_answer("allow-always")
    remote(a.udid, "stop")
    checks_before = len(checks)
    r = open_with_answer("allow-always", "09-consent-text.png", check_text=True)
    if len(checks) == checks_before:
        check("1. the consent prompt showed after Stop", False)
    check("   open ran after Always Allow", r.get("ok"))

    # 2. hand_over returns at once; commands meanwhile are refused; Done ends it, posts a note, and the next
    # result carries how long the person had the page.
    since = int(time.time() * 1000)
    r = step("hand_over", {"reason": "Please sign in to the shop, then tap Done."})
    hid = r.get("handover_id")
    check("2. hand_over returns at once with a hand-over id", r.get("ok") and r["_seconds"] < 6 and hid == r["_id"])
    status, view = handover(hid)
    check("   the plugin has the hand-over, active", status == 202 and view.get("state") == "active")
    state = remote(a.udid, "state")
    check("   the bar shows the reason and Done", "[Done]" in state.get("bar", "") and "sign in" in state.get("bar", ""))
    shot("03-handover-bar.png")
    r2 = step("snapshot", {})
    check("   a command during the hand-over is refused at once, naming it",
          r2.get("error") == "person_in_control" and r2["_seconds"] < 6 and r2.get("handover_id") == hid)
    watcher = background(lambda: handover(hid, 20))
    time.sleep(1.0)
    remote(a.udid, "done")
    status, view = watcher.join(30)
    check("   Done ends it: a waiting watcher learns done at once", status == 200 and view.get("state") == "done")
    time.sleep(1.0)
    notes = channel_posts(base, token, a.channel, since)
    check("   the plugin posted the note as the bot", any(n.endswith("gave the page back") for n in notes))
    print("  notes:", notes)
    r3 = step("snapshot", {})
    check("   the next result says the person had the page and tapped Done",
          (r3.get("outcome") or "").startswith("The person had the page for") and r3.get("person_had_page_s") is not None)

    # 3. A forced WebSocket reconnect while a command runs; then a command sent right as the socket reconnects.
    running = background(lambda: step("wait", {"seconds": 8}, timeout=60))
    time.sleep(2.0)
    state = remote(a.udid, "ws-reconnect")
    shot("05-ws-reconnect-mid-command.png")
    r = running.join(60)
    check("3. a command survives a forced WebSocket reconnect mid-run", r.get("ok") and "waited 8s" in (r.get("outcome") or ""))
    remote(a.udid, "ws-reconnect")
    r = step("snapshot", {}, timeout=30)
    check("   a command sent while the socket reconnects is delivered (resume replays it)", r.get("ok"))
    state = remote(a.udid, "state")
    print("  device events:", state.get("events"))

    # 4. The bot's process dies mid-command; a cancel later stops it on the phone.
    cid = str(uuid.uuid4())
    child = subprocess.Popen([sys.executable, os.path.abspath(__file__), "--user", a.user, "--channel", a.channel,
                              "--one", "wait", "--args", json.dumps({"seconds": 20}), "--id", cid, "--timeout", "60"],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=os.environ.copy())
    state = wait_for(lambda st: st.get("runningAction") == "wait", 15)
    time.sleep(1.5)
    child.send_signal(signal.SIGKILL)
    child.wait()
    check("4. the bot's process was killed while its wait ran on the phone", state.get("runningAction") == "wait")
    cancel_at = time.time()
    status, cancel = http(base, token, "POST", PLUGIN + f"/v2/commands/{cid}/cancel")
    check("   cancel of the running command: cancel_requested_running",
          status == 200 and cancel.get("outcome") == "cancel_requested_running")
    status, view = http(base, token, "GET", PLUGIN + f"/v2/commands/{cid}?wait=20")
    took = time.time() - cancel_at
    shot("06-cancelled-command.png")
    result = view.get("result") or {}
    check(f"   the phone stopped it and answered cancelled ({took:.1f}s after the cancel)",
          view.get("state") == "done" and result.get("error") == "cancelled" and took < 5)
    print("  result:", json.dumps(result)[:300])
    # A queued command cancelled while another runs is answered at once.
    first = background(lambda: step("wait", {"seconds": 6}, timeout=60))
    wait_for(lambda st: st.get("runningAction") == "wait", 10)
    qid = str(uuid.uuid4())
    queued = background(lambda: step("snapshot", {}, timeout=60, cid=qid))
    wait_for(lambda st: st.get("queued") == 1, 10)
    status, cancel = http(base, token, "POST", PLUGIN + f"/v2/commands/{qid}/cancel")
    q = queued.join(30)
    check("   a queued (claimed) command cancelled is answered cancelled before the running one ends",
          cancel.get("outcome") == "cancel_requested_running" and q.get("error") == "cancelled" and first.alive())
    first.join(30)

    # 5. The watchdog counts foreground time only: a slow eval and a wait across a trip to the background.
    step("navigate", {"url": a.page}, timeout=60)
    slow = background(lambda: step("eval", {"purpose": "Wait for the page's slow work, then read the title",
                                            "code": "await new Promise(r => setTimeout(r, 8000));\nreturn 'slow done: ' + document.title;",
                                            "timeout_ms": 10000}, timeout=120))
    time.sleep(2.0)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "com.apple.Preferences"], capture_output=True)
    time.sleep(25.0)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, bundle], capture_output=True)
    time.sleep(1.5)
    shot("08-watchdog-after-background.png")
    r = slow.join(120)
    state = remote(a.udid, "state")
    check("5. an eval (13 s watchdog) across 25 s in the background finishes, not page_frozen",
          r.get("ok") and str(r.get("value", "")).startswith("slow done") and r.get("error") != "page_frozen")
    check("   the browser is still open", state.get("browserOpen"))
    print("  eval:", {k: r.get(k) for k in ("ok", "error", "value", "duration_ms", "_seconds")})
    # The simulator does not always suspend a backgrounded app (above, the eval may finish in the background), so
    # the race is forced too: the app and its WebContent process are stopped (SIGSTOP, as iOS suspends both) for
    # 25 s while the eval's page timer runs, then continued. A watchdog of wall-clock time is overdue on the way back
    # and would declare the page frozen; one of foreground time is not.
    slow = background(lambda: step("eval", {"purpose": "Wait for the page's slow work, then read the title",
                                            "code": "await new Promise(r => setTimeout(r, 8000));\nreturn 'slow done: ' + document.title;",
                                            "timeout_ms": 10000}, timeout=120))
    time.sleep(2.0)
    app, web = sim_processes(a.udid)
    for pid in web + [app]:
        os.kill(pid, signal.SIGSTOP)
    time.sleep(25.0)
    for pid in web + [app]:
        os.kill(pid, signal.SIGCONT)
    r = slow.join(120)
    time.sleep(1.0)
    state = remote(a.udid, "state")
    shot("08b-watchdog-after-suspension.png")
    check(f"   an eval across a 25 s suspension of the app and its WebContent ({len(web)}) finishes, not page_frozen",
          app and web and r.get("ok") and str(r.get("value", "")).startswith("slow done") and r.get("error") != "page_frozen")
    check("   the browser is still open after the suspension", state.get("browserOpen"))
    print("  suspended eval:", {k: r.get(k) for k in ("ok", "error", "value", "duration_ms", "outcome", "_seconds")})
    waiting = background(lambda: step("wait", {"seconds": 5}, timeout=120))
    time.sleep(1.0)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "com.apple.Preferences"], capture_output=True)
    time.sleep(15.0)
    subprocess.run(["xcrun", "simctl", "launch", a.udid, bundle], capture_output=True)
    r = waiting.join(120)
    check("   a wait across 15 s in the background answers with a page (no page_frozen)",
          r.get("ok") and r.get("observation") and r.get("error") != "page_frozen")

    # 6. The app terminated mid-command: the relaunch answers app_restarted with the phase; a hand-over ends app_lost.
    cid = str(uuid.uuid4())
    running = background(lambda: step("wait", {"seconds": 20}, timeout=90, cid=cid))
    state = wait_for(lambda st: st.get("pending", {}).get(cid) == "executing", 15)
    check("6. the running command's phase is saved (executing)", state.get("pending", {}).get(cid) == "executing")
    relaunch()
    r = running.join(90)
    time.sleep(4.0)
    shot("04-app-restarted.png")
    check("   after the relaunch the bot gets app_restarted, phase executing",
          r.get("error") == "app_restarted" and r.get("phase") == "executing" and r["_seconds"] < 30)
    print("  result:", {k: r.get(k) for k in ("error", "phase", "outcome", "_seconds")})
    time.sleep(4.0)
    step("open", {"url": a.page}, timeout=60)  # the bot drives again (always allowed), so Stop has a bot to stop
    remote(a.udid, "stop")
    cid = str(uuid.uuid4())
    pending = background(lambda: step("open", {"url": a.page}, timeout=90, cid=cid))
    state = wait_for(lambda st: st.get("consentVisible"), 30)
    check("   a command waiting for the person's permission is saved as consent", state.get("pending", {}).get(cid) == "consent")
    relaunch()
    r = pending.join(90)
    check("   after the relaunch: app_restarted, phase consent", r.get("error") == "app_restarted" and r.get("phase") == "consent")
    time.sleep(6.0)
    r = open_with_answer("allow-always")
    since = int(time.time() * 1000)
    r = step("hand_over", {"reason": "Check the cart, then tap Done."})
    hid = r.get("handover_id")
    relaunch()
    status, view = handover(hid, 20)
    if view.get("state") == "active":
        status, view = handover(hid, 20)
    check("   a hand-over the relaunch interrupted ends as app_lost", view.get("state") == "app_lost")
    time.sleep(1.0)
    notes = channel_posts(base, token, a.channel, since)
    check("   with its note", any("Relay app closed before they gave the page back" in n for n in notes))
    print("  notes:", notes)
    time.sleep(5.0)
    report(a, log, checks, "durability")



COUNTER_HTML = """<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><title>Smoke counter</title>
<style>body{font:18px -apple-system,system-ui;padding:80px 20px;text-align:center}button{font-size:22px;padding:14px 28px}</style>
</head><body><h1 id="label">LABEL</h1><p>Count: <b id="count">0</b></p><button id="plus">Add one</button>
<p id="data">no data</p>
<script src="app.js"></script></body></html>"""
COUNTER_JS = """const show = () => { document.getElementById('count').textContent = localStorage.getItem('count') || '0'; };
document.getElementById('plus').addEventListener('click', () => {
  localStorage.setItem('count', String((+localStorage.getItem('count') || 0) + 1)); show(); console.log('count', localStorage.getItem('count'));
});
const showData = async () => { const d = await relay.data('greeting'); if (d) document.getElementById('data').textContent = 'data: ' + d.value.text + ' (' + relay.age(d.updatedAt) + ')'; };
relay.onData(showData); showData(); show(); console.log('counter ready');
"""


def apps_cases(a, base, token, step, log):
    """--apps: bot apps end to end through the plugin and the device, no model."""
    checks = []

    def check(label, ok):
        checks.append((label, bool(ok)))
        print(("PASS " if ok else "FAIL ") + label)

    def api(method, path, body=None):
        return http(base, token, method, PLUGIN + "/v1/apps" + path, body, timeout=60)

    def files(label):
        return {"index.html": base64.b64encode(COUNTER_HTML.replace("LABEL", label).encode()).decode(),
                "app.js": base64.b64encode(COUNTER_JS.encode()).decode()}

    def apps_remote(*args):
        out = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-remote.py"),
                              a.udid, "apps"] + list(args), capture_output=True, text=True,
                             env=dict(os.environ, RELAY_REMOTE_TIMEOUT="30"))
        try:
            return json.loads(out.stdout).get("extra", {})
        except ValueError:
            return {"error": out.stderr.strip() or out.stdout.strip()}

    def shot(name):
        screenshot(a.udid, os.path.join(a.out, "apps-" + name + ".png"))

    def text_of(res):
        return visible_text(res.get("observation") or res.get("page") or "")

    status, app = api("POST", "", {"user_id": a.user, "channel_id": a.channel, "slug": "smoke-counter", "name": "Smoke Counter",
                                   "icon": "🔢", "color": "#ff9500"})
    check("create an app (201, id from the slug)", status == 201 and app.get("id", "").startswith("smoke-counter"))
    app_id = app["id"]
    status, pushed = api("POST", f"/{app_id}/versions", {"files": files("Counter v1"), "message": "v1"})
    check("push v1", status == 200 and pushed["version"]["id"] == "v1")
    r = step("app_report", {"app": app_id, "version": "v1", "wait_ms": 3000}, timeout=10)
    check("app_report while closed: not open, v1 cached on the device", r.get("ok") and r.get("open") is False and r.get("cached_version") == "v1")
    r = step("app_open", {"app": app_id}, timeout=30)
    check("app_open shows v1 (no prompt)", r.get("ok") and r.get("version") == "v1" and "Counter v1" in text_of(r))
    plus = find(r.get("observation"), "add one")
    r = step("click", {"index": plus})
    r = step("click", {"index": find(r.get("observation"), "add one")})
    check("browser click on the app's button: count 2", r.get("ok") and "Count: 2" in text_of(r))
    r = step("console", {})
    check("console has the app's lines", r.get("ok") and any("count 2" in line for line in r.get("console", [])))
    r = step("eval", {"code": "return localStorage.getItem('count')", "purpose": "read the counter", "app": app_id})
    check("eval on the own app runs without a sheet (approval app)", r.get("ok") and r.get("value") == "2" and r.get("approval") == "app")
    r = step("screenshot", {})
    check("screenshot of the app", r.get("ok") and r.get("image_saved"))
    shot("1-open-v1")
    started = time.time()
    status, pushed = api("POST", f"/{app_id}/versions", {"files": files("Counter v2"), "message": "v2 label"})
    r = step("app_report", {"app": app_id, "version": "v2", "wait_ms": 3000}, timeout=10)
    seconds = time.time() - started
    check(f"push v2 while open: reloaded v2 in {seconds:.2f}s (push to report), no errors",
          r.get("ok") and r.get("reloaded") and r.get("version") == "v2" and not r.get("errors") and seconds < 3.0)
    r = step("snapshot", {})
    check("v2 shows, the count (localStorage) is kept", "Counter v2" in text_of(r) and "Count: 2" in text_of(r))
    shot("2-v2-count-kept")
    status, _ = api("PUT", f"/{app_id}/data/greeting", {"text": "hello from the bot"})
    time.sleep(1.5)
    r = step("snapshot", {})
    check("data put reaches the open page (relay:data)", status == 200 and "hello from the bot" in text_of(r))
    shot("3-data")
    status, rolled = api("POST", f"/{app_id}/rollback", {"version": "v1"})
    r = step("app_report", {"app": app_id, "version": "v3", "wait_ms": 3000}, timeout=10)
    r2 = step("snapshot", {})
    check("rollback to v1 makes v3 with v1's files", status == 200 and rolled["version"]["id"] == "v3" and rolled["version"]["from"] == "v1"
          and r.get("reloaded") and "Counter v1" in text_of(r2) and "Count: 2" in text_of(r2))
    status, renamed = api("PATCH", f"/{app_id}", {"name": "Renamed Counter", "icon": "🧮"})
    r = step("eval", {"code": "return [location.origin, localStorage.getItem('count')]", "purpose": "origin and count after rename", "app": app_id})
    check("rename keeps the id (origin) and the data", status == 200 and renamed["id"] == app_id and renamed["name"] == "Renamed Counter"
          and r.get("value") == ["relayapp://" + app_id, "2"])
    apps_remote("do=reset", "app=" + app_id)
    time.sleep(1.5)
    r = step("snapshot", {})
    check("Reset Data clears the app's storage (count 0)", "Count: 0" in text_of(r))
    shot("4-reset")
    step("close", {})
    status, deleted = api("DELETE", f"/{app_id}")
    status_list, listed = api("GET", f"?user_id={a.user}")
    check("delete removes it from the list", status == 200 and all(x["id"] != app_id for x in listed.get("apps", [])))
    status, again = api("POST", "", {"user_id": a.user, "channel_id": a.channel, "slug": app_id, "name": "Again"})
    check("a deleted app's id is never given out again", status == 201 and again["id"] != app_id)
    api("DELETE", f"/{again['id']}")
    report(a, log, checks, "apps")


NATIVE_HTML = """<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><title>Native Helpers</title>
<style>
:root{color-scheme:light dark;--bg:#f2f2f7;--card:#fff;--ink:#111;--dim:#6b6b70;--ok:#1f9d55;--bad:#d64545}
@media (prefers-color-scheme:dark){:root{--bg:#000;--card:#1c1c1e;--ink:#f2f2f7;--dim:#98989f}}
body{margin:0;background:var(--bg);color:var(--ink);font:15px -apple-system,system-ui;padding:calc(env(safe-area-inset-top) + 8px) 14px 40px}
h1{font-size:22px;margin:8px 110px 12px 2px}
.card{background:var(--card);border-radius:14px;padding:12px 14px;margin:0 0 10px}
.card h3{margin:0 0 6px;font-size:15px;display:flex;gap:8px;align-items:center}
.dot{width:9px;height:9px;border-radius:5px;background:var(--ok);flex:none}.bad .dot{background:var(--bad)}
.big{font-size:34px;font-weight:700;margin:4px 0}
pre{margin:0;white-space:pre-wrap;word-break:break-word;font:12px ui-monospace,Menlo;color:var(--dim);max-height:220px;overflow:auto}
img{width:64px;height:64px;border-radius:8px;image-rendering:pixelated}
</style></head><body><h1>Native Helpers</h1><div id="log"></div>
<script>
window.render = (title, data, ok = true, big) => {
  const card = document.createElement('div');
  card.className = 'card' + (ok ? '' : ' bad');
  const h = document.createElement('h3'); h.innerHTML = '<span class="dot"></span>'; h.append(title); card.append(h);
  if (big !== undefined) { const b = document.createElement('div'); b.className = 'big'; b.textContent = big; card.append(b); }
  if (data instanceof Node) card.append(data);
  else if (data !== undefined) { const p = document.createElement('pre'); p.textContent = typeof data === 'string' ? data : JSON.stringify(data, null, 1); card.append(p); }
  document.getElementById('log').prepend(card);
  return card;
};
window.clearLog = () => { document.getElementById('log').innerHTML = ''; };
console.log('native helpers app', typeof relay.fetch, typeof relay.browse);
</script></body></html>"""

SITE = "http://127.0.0.1:8894"


def native_cases(a, base, token, step, log):
    """--native-helpers: relay.fetch / relay.browse from a bot app, the Browser tile; real AXe touches."""
    checks, shots_index, sign_ins = [], [], []
    shots = a.shots or a.out
    os.makedirs(shots, exist_ok=True)
    server = None

    def check(label, ok, detail=None):
        checks.append((label, bool(ok)))
        print(("PASS " if ok else "FAIL ") + label + ("" if ok or detail is None else "  -> " + json.dumps(detail)[:600]))

    def shot(name, what):
        path = os.path.join(shots, name + ".png")
        screenshot(a.udid, path)
        shots_index.append({"file": name + ".png", "what": what, "at": time.strftime("%Y-%m-%d %H:%M:%S")})

    def axe(*args):
        return subprocess.run([a.axe, *args, "--udid", a.udid], capture_output=True, text=True)

    def has_id(identifier):
        out = axe("describe-ui").stdout
        return ('"' + identifier + '"') in out

    def apps_remote(*args, timeout="60"):
        out = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-remote.py"),
                              a.udid, "apps"] + list(args), capture_output=True, text=True,
                             env=dict(os.environ, RELAY_REMOTE_TIMEOUT=timeout))
        try:
            return json.loads(out.stdout)
        except ValueError:
            return {"ok": False, "error": out.stderr.strip() or out.stdout.strip()}

    def js(code, timeout="120"):
        """The body of an async function in the open app's page world; its value (or {'__error': ...})."""
        r = apps_remote("do=js", "app=" + app_id, "code=" + code, timeout=timeout)
        if not r.get("ok"):
            return {"__error": r.get("error")}
        return r.get("extra", {}).get("value")

    def last_login():
        try:
            return json.loads(urllib.request.urlopen(SITE + "/__last_login", timeout=5).read())
        except Exception:
            return {}

    def login_in_browser():
        """The login form in Relay's browser (as session-server.py draws it on a 402 pt wide screen): password, Sign in,
        with real AXe touches and typing. AXe's typing into the password field sometimes does not land (the site then
        answers "Wrong password" and every later check fails), and the page is not in the accessibility tree, so the
        site says how the attempt went (/__last_login: ok, the password's length) and it is tried again, at most three
        times; after a wrong password the form sits 39 pt lower (the error line). Returns the attempts used, 0 when
        none signed in."""
        shift = 0
        for attempt in range(1, 4):
            seq = last_login().get("seq", 0)
            axe("tap", "-x", "200", "-y", str(478 + shift))
            time.sleep(1.2)
            # RELAY_SMOKE_SPOIL_FIRST_SIGNIN=1 types a wrong password first: the retry path, on purpose.
            axe("type", "wrong" if attempt == 1 and os.environ.get("RELAY_SMOKE_SPOIL_FIRST_SIGNIN") else "relay")
            time.sleep(0.6)
            axe("tap", "-x", "200", "-y", str(542 + shift))
            outcome = {}
            for _ in range(24):
                time.sleep(0.25)
                outcome = last_login()
                if outcome.get("seq", 0) > seq:
                    break
            time.sleep(1.5)
            if outcome.get("seq", 0) > seq and outcome.get("ok"):
                sign_ins.append(attempt)
                return attempt
            posted = outcome.get("seq", 0) > seq
            print("  sign-in attempt %d: %s; trying again" % (attempt, "wrong password (%d characters arrived)" % outcome.get("password_length", 0) if posted else "the form was not sent"))
            if posted:
                shift = 39
        sign_ins.append(0)
        return 0

    try:
        urllib.request.urlopen(SITE + "/__last_login", timeout=3).read()
    except urllib.error.HTTPError:
        sys.exit("the test site on %s is an older session-server.py without /__last_login: stop it and run again" % SITE)
    except Exception:
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-agent-browser-testpage", "session-server.py")
        server = subprocess.Popen([sys.executable, script, "--port", "8894"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(1.0)
        print("started", script)

    # The app (made once, a new version each run).
    status, listed = http(base, token, "GET", PLUGIN + "/v1/apps?user_id=" + a.user)
    app = next((x for x in listed.get("apps", []) if x.get("name") == "Native Helpers"), None)
    if not app:
        status, app = http(base, token, "POST", PLUGIN + "/v1/apps", {"user_id": a.user, "channel_id": a.channel, "slug": "native-helpers",
                                                                    "name": "Native Helpers", "icon": "🔌", "color": "#34c759"})
    app_id = app["id"]
    status, pushed = http(base, token, "POST", PLUGIN + f"/v1/apps/{app_id}/versions",
                          {"files": {"index.html": base64.b64encode(NATIVE_HTML.encode()).decode()}, "message": "native helpers smoke"})
    check("push the Native Helpers app", status == 200, pushed)

    # 1. The Browser tile.
    apps_remote("do=tab")
    time.sleep(1.0)
    shot("browser-tile", "The Apps tab: the Browser tile first, before the bot apps")
    tiles = []

    def walk(n):
        if (n.get("AXUniqueId") or "").startswith(("relay-app-", "relay-apps-browser")) and n.get("frame"):
            tiles.append((n["frame"]["y"], n["frame"]["x"], n["AXUniqueId"]))
        for c in n.get("children", []):
            walk(c)
    for n in json.loads(axe("describe-ui").stdout or "[]"):
        walk(n)
    check("the Browser tile is the first tile of the grid", tiles and min(tiles)[2] == "relay-apps-browser", sorted(tiles)[:3])
    r = axe("tap", "--id", "relay-apps-browser")
    time.sleep(1.8)
    shot("browser-tile-opened", "Tapped the Browser tile (AXe): an empty page, the address field focused, the keyboard up")
    top = apps_remote("do=state").get("extra", {}).get("top")
    check("the tile opens Relay's browser (BrowserScreen on top; the keyboard: see the screenshot)", r.returncode == 0 and top == "BrowserScreen", top)
    axe("type", "github.com")
    axe("key", "40")
    time.sleep(6.0)
    shot("browser-tile-github", "github.com typed with the keyboard (AXe) and Return: the page loaded in Relay's browser")
    pending = background(lambda: step("snapshot", {}, timeout=60))
    for _ in range(30):
        if not pending.alive():
            break
        st = remote(a.udid, "state")
        if st.get("consentVisible"):
            remote(a.udid, "allow")
        time.sleep(1.0)
    r = pending.join(60) or {}
    if remote(a.udid, "state").get("offscreen"):
        # docs/relay-agent-offscreen.md: the agent never drives the person's own browser; it is told the address.
        check("offscreen: the agent does not take the person's tile browser; no_browser names github.com",
              r.get("error") == "no_browser" and "github.com" in (r.get("detail") or r.get("outcome") or ""), r.get("detail") or r.get("outcome"))
    else:
        check("the agent's snapshot works on the tile's browser (github.com)", r.get("ok") and "github.com" in (r.get("url") or ""), r.get("error"))
    shot("browser-tile-agent", "The bot's snapshot on that browser: the agent bar is on it like on any browser")
    step("close", {})
    time.sleep(1.0)

    # 2. Signed out, then a sign-in in Relay's browser, then relay.fetch.
    r = apps_remote("do=open", "app=" + app_id, timeout="30")
    check("open the app", r.get("ok"), r.get("error"))
    v = js("clearLog(); const out = await relay.fetch('" + SITE + "/logout'); const r = await relay.fetch('" + SITE + "/api/me');"
           " let plain; try { plain = 'status ' + (await fetch('" + SITE + "/api/me')).status } catch (e) { plain = e.name + ': ' + e.message }"
           " const body = await r.json(); render('Before sign-in: relay.fetch /api/me', {status: r.status, body, plainFetch: plain}, false, r.status + ' ' + body.error);"
           " return {logout: out.status, status: r.status, body, plain}")
    check("signed out: relay.fetch gets 401 from the no-CORS JSON; plain fetch fails (CORS)",
          isinstance(v, dict) and v.get("status") == 401 and "Load failed" in (v.get("plain") or ""), v)
    shot("1-before-signin", "Before the sign-in: the app's relay.fetch of the cookie-protected JSON answers 401; plain fetch() fails (no CORS)")
    apps_remote("do=close", "app=" + app_id)
    time.sleep(0.8)
    apps_remote("do=tab")
    time.sleep(0.8)
    axe("tap", "--id", "relay-apps-browser")
    time.sleep(1.8)
    axe("type", SITE + "/login?return_to=/account")
    axe("key", "40")
    time.sleep(2.5)
    shot("2a-browser-login", "Relay's browser (Browser tile) on the test site's sign-in page")
    attempts = login_in_browser()
    check("the sign-in in Relay's browser went through (attempts: %d)" % attempts, attempts > 0, last_login())
    shot("2b-browser-signed-in", "Signed in with real taps (AXe) in Relay's browser")
    axe("tap", "-x", "37", "-y", "102")
    time.sleep(1.2)
    r = apps_remote("do=open", "app=" + app_id, timeout="30")
    v = js("const r = await relay.fetch('" + SITE + "/api/me'); const body = await r.json(); const again = await (await relay.fetch('" + SITE + "/api/me')).json();"
           " render('After sign-in: relay.fetch /api/me', {status: r.status, url: r.url, body, seenNext: again.seen}, r.ok, 'Hello ' + body.user + ' · balance ' + body.balance);"
           " return {status: r.status, body, again}")
    check("after the sign-in in Relay's browser the app reads the JSON with relay.fetch",
          isinstance(v, dict) and v.get("status") == 200 and v["body"].get("user") == "carol", v)
    check("Set-Cookie answers are written back (the counter cookie comes back incremented)",
          isinstance(v, dict) and v.get("again", {}).get("seen") == v.get("body", {}).get("seen", -9) + 1, v)
    shot("3-fetch-after-signin", "After the sign-in: the app's relay.fetch reads the cookie-protected, no-CORS JSON")

    # 3. relay.fetch details.
    v = js("const S = '" + SITE + "'; const j = await (await relay.fetch(S + '/echo', {method: 'POST', body: {a: 1, b: 'ü'}})).json();"
           " const f = await (await relay.fetch(S + '/echo', {method: 'POST', body: new URLSearchParams({x: '1 2'})})).json();"
           " const fd = new FormData(); fd.append('k', 'v'); fd.append('file', new Blob([new Uint8Array([1, 2, 3])]), 'f.bin');"
           " const m = await (await relay.fetch(S + '/echo', {method: 'PUT', body: fd, headers: {'X-Test': 'yes'}})).json();"
           " const rd = await relay.fetch(S + '/redirect?n=3'); const man = await relay.fetch(S + '/redirect?n=1', {redirect: 'manual'});"
           " let err; try { await relay.fetch(S + '/redirect?n=1', {redirect: 'error'}) } catch (e) { err = [e.name, e.code] }"
           " let bad; try { await relay.fetch('ftp://example.com/') } catch (e) { bad = [e.name, e.code] }"
           " let dns; try { await relay.fetch('https://no-such-host.invalid/') } catch (e) { dns = [e.name, e.code] }"
           " const ac = new AbortController(); setTimeout(() => ac.abort(), 150); let aborted; try { await relay.fetch(S + '/big?mb=60', {signal: ac.signal}) } catch (e) { aborted = e.name }"
           " const head = await relay.fetch(S + '/api/me', {method: 'HEAD'});"
           " const out = {json: [j.headers['Content-Type'], j.body], ua: j.headers['User-Agent'], form: [f.headers['Content-Type'], f.body], multipart: [m.method, m.headers['Content-Type'].split(';')[0], m.body_bytes, m.headers['X-Test']],"
           " redirect: [rd.status, rd.url, rd.redirected, rd.relay.redirects.length], manual: [man.status, man.headers.get('location')], err, bad, dns, aborted, head: [head.status, (await head.text()).length]};"
           " render('relay.fetch: bodies, redirects, errors, abort', out, true); return out", timeout="90")
    ok = isinstance(v, dict)
    check("JSON body (object → application/json)", ok and v["json"] == ["application/json", '{"a":1,"b":"ü"}'], v)
    check("form body (URLSearchParams)", ok and v["form"][0].startswith("application/x-www-form-urlencoded") and v["form"][1] == "x=1+2", v)
    check("multipart body (FormData) with a custom header, PUT", ok and v["multipart"][:2] == ["PUT", "multipart/form-data"] and v["multipart"][3] == "yes", v)
    check("a mobile Safari user agent", ok and "iPhone" in v["ua"] and "Safari/604.1" in v["ua"] and "Mobile/" in v["ua"], v)
    check("redirects followed (3 hops, final url, redirected)", ok and v["redirect"][1].endswith("/api/me") and v["redirect"][2] is True and v["redirect"][3] == 3, v)
    check("redirect: manual returns the 302", ok and v["manual"] == [302, "/api/me"], v)
    check("redirect: error, a bad scheme, an unknown host throw TypeErrors with codes",
          ok and v["err"] == ["TypeError", "redirect"] and v["bad"] == ["TypeError", "invalid_url"] and v["dns"] == ["TypeError", "network"], v)
    check("an AbortSignal aborts (AbortError)", ok and v["aborted"] == "AbortError", v)
    check("HEAD has no body", ok and v["head"] == [200, 0], v)

    # 4. relay.browse of a page built by JavaScript.
    v = js("const S = '" + SITE + "'; const read = () => ({items: [...document.querySelectorAll('li.item')].map(li => li.textContent), globals: window.__dynamicData || null});"
           " const page = await relay.browse(S + '/dynamic', read, {waitFor: 'li.item', detail: true});"
           " const iso = await relay.browse(S + '/dynamic', read, {world: 'isolated', waitFor: 'li.item'});"
           " const args = await relay.browse(S + '/dynamic', async (a, b) => a + b + document.querySelectorAll('li').length, {args: [2, 3], waitFor: () => document.body.dataset.ready === '1'});"
           " let thrown; try { await relay.browse(S + '/dynamic', () => { throw new Error('boom') }) } catch (e) { thrown = [e.name, e.code, e.message] }"
           " let wt; try { await relay.browse(S + '/dynamic', () => 1, {waitFor: '#never', timeout: 2500}) } catch (e) { wt = e.code }"
           " const k1 = await relay.browse(S + '/dynamic', () => (window.__visits = (window.__visits || 0) + 1), {keep: 'shop', waitFor: 'li.item', detail: true});"
           " const k2 = await relay.browse(null, () => (window.__visits = (window.__visits || 0) + 1), {keep: 'shop', detail: true});"
           " const closed = await relay.browse.close('shop');"
           " const tick = await relay.browse(S + '/throttle', () => window.__ticks, {waitFor: () => window.__ticks && window.__ticks.done});"
           " const out = {page: {items: page.value.items, globals: page.value.globals, status: page.status, ms: page.ms}, isolated: iso, args, thrown, wt, keep: [k1.value, k2.value, k2.reused, closed], hiddenTicks2s: tick};"
           " render('relay.browse: a page built by JavaScript', out, true, page.value.items.length + ' items · total $' + page.value.globals.total); return out", timeout="120")
    ok = isinstance(v, dict)
    check("page world: the JS-built list and the site's globals", ok and len(v["page"]["items"]) == 5 and v["page"]["globals"]["total"] == 80, v)
    check("isolated world: the same DOM, no site globals", ok and len(v["isolated"]["items"]) == 5 and v["isolated"]["globals"] is None, v)
    check("args and a function waitFor", ok and v["args"] == 10, v)
    check("a thrown error comes back as RelayBrowseError script_error", ok and v["thrown"] == ["RelayBrowseError", "script_error", "relay.browse: boom"], v)
    check("waitFor that never matches: wait_timeout", ok and v["wt"] == "wait_timeout", v)
    check("keep: the second call reuses the tab (its globals persist), close frees it", ok and v["keep"][:3] == [1, 2, True] and v["keep"][3].get("closed") == 1, v)
    check("the hidden page is not throttled (≥ 100 animation frames in 2 s)", ok and v["hiddenTicks2s"]["frames"] >= 100, v)
    shot("4-browse-dynamic", "relay.browse: content built by JavaScript, read in the page world and the isolated world")

    # 5. relay.browse of a page that needs a sign-in.
    v = js("await relay.fetch('" + SITE + "/logout'); try { await relay.browse('" + SITE + "/account', () => document.body.innerText, {interactive: false}); return 'no error' }"
           " catch (e) { render('relay.browse, interactive: false', {name: e.name, code: e.code, blockers: e.blockers, url: e.url}, false); return [e.code, e.blockers, e.url] }")
    check("signed out, interactive false: needs_person naming the login blocker", v == ["needs_person", ["login"], SITE + "/login?return_to=/account"], v)
    code = ("try { const r = await relay.browse('" + SITE + "/account', () => document.getElementById('hello').textContent,"
            " {waitFor: () => /Signed in/.test(document.body.innerText), detail: true});"
            " render('relay.browse after the person signed in', {value: r.value, url: r.url, person: r.person, person_ms: r.person_ms, ms: r.ms}, true, r.value); return r }"
            " catch (e) { render('relay.browse', {code: e.code, message: e.message}, false); return {code: e.code, message: e.message} }")
    pending = background(lambda: js(code, timeout="240"))
    shown = False
    for _ in range(40):
        if has_id("relay-agent-browser-done"):
            shown = True
            break
        time.sleep(0.5)
    time.sleep(0.8)
    shot("5a-browse-needs-signin", "relay.browse hit a sign-in: Relay's browser shows the page with the bar (Done, Stop)")
    check("the page that needs a sign-in is shown in Relay's browser with the bar", shown)
    attempts = login_in_browser()
    check("the person's sign-in on the shown page went through (attempts: %d)" % attempts, attempts > 0, last_login())
    shot("5b-person-signed-in", "The person signed in with real taps (AXe); the page shows the account")
    axe("tap", "--id", "relay-agent-browser-done")
    v = pending.join(90)
    time.sleep(1.0)
    check("after Done the app gets the page's text", isinstance(v, dict) and v.get("value") == "Signed in as carol" and v.get("person") == "done", v)
    shot("5c-app-got-result", "Back in the app after Done: relay.browse returned the signed-in page's text")
    js("await relay.fetch('" + SITE + "/logout'); return 1")
    stop_code = ("try { await relay.browse('" + SITE + "/account', () => 1); return 'no error' } catch (e) { render('relay.browse, the person tapped Stop', {code: e.code, message: e.message}, false); return e.code }")
    pending = background(lambda: js(stop_code, timeout="240"))
    for _ in range(40):
        if has_id("relay-agent-browser-stop"):
            break
        time.sleep(0.5)
    time.sleep(0.5)
    axe("tap", "--id", "relay-agent-browser-stop")
    v = pending.join(60)
    check("Stop on the bar answers cancelled", v == "cancelled", v)
    axe("tap", "-x", "37", "-y", "102")
    time.sleep(1.0)
    if not apps_remote("do=state").get("extra", {}).get("openApp"):
        apps_remote("do=open", "app=" + app_id, timeout="30")

    # 6. The real internet.
    mac_count = None
    try:
        req = urllib.request.Request("https://github.com/users/wowlocal/contributions", headers={"User-Agent": "Mozilla/5.0"})
        html = urllib.request.urlopen(req, timeout=20).read().decode()
        import re
        found = re.search(r"([\d,]+)\s+contributions?\s+in the last year", html)
        mac_count = found.group(1) if found else None
    except Exception as e:
        print("  the Mac's own fetch of GitHub failed:", e)
    v = js("const r = await relay.fetch('https://github.com/users/wowlocal/contributions'); const html = await r.text();"
           " const m = html.match(/([\\d,]+)\\s+contributions?\\s+in the last year/); const days = (html.match(/data-date=/g) || []).length;"
           " const api = await relay.fetch('https://api.github.com/users/wowlocal', {headers: {Accept: 'application/vnd.github+json'}}); const u = await api.json();"
           " render('GitHub: wowlocal, last year', {status: r.status, bytes: html.length, days, ms: r.relay.ms}, r.ok, (m ? m[1] : '?') + ' contributions');"
           " render('api.github.com/users/wowlocal (JSON)', {status: api.status, login: u.login, public_repos: u.public_repos, followers: u.followers, since: u.created_at}, api.ok);"
           " return {status: r.status, count: m && m[1], days, api: [api.status, u.login, u.public_repos]}", timeout="90")
    check("relay.fetch reads github.com/users/wowlocal/contributions and the count parses (Mac's own fetch: %s)" % mac_count,
          isinstance(v, dict) and v.get("status") == 200 and v.get("count") and (mac_count is None or v["count"] == mac_count), v)
    check("a JSON API (api.github.com)", isinstance(v, dict) and v.get("api", [0])[:2] == [200, "wowlocal"], v)
    shot("6-github", "The real internet: the owner's GitHub contribution count (relay.fetch + parse) and a JSON API")

    # 7. Large and binary.
    v = js("const S = '" + SITE + "'; let t = Date.now(); const r = await relay.fetch(S + '/big?mb=8'); const buf = await r.arrayBuffer(); const ms = Date.now() - t;"
           " const hex = [...new Uint8Array(await crypto.subtle.digest('SHA-256', buf))].map(b => b.toString(16).padStart(2, '0')).join('');"
           " t = Date.now(); const rows = await (await relay.fetch(S + '/big.json?mb=3')).json(); const jsonMs = Date.now() - t;"
           " const img = await relay.fetch(S + '/image.png'); const blob = await img.blob(); const el = new Image(); el.src = URL.createObjectURL(blob); await el.decode();"
           " const ihex = [...new Uint8Array(await crypto.subtle.digest('SHA-256', await blob.arrayBuffer()))].map(b => b.toString(16).padStart(2, '0')).join('');"
           " t = Date.now(); const bigValue = await relay.browse(S + '/dynamic', () => 'x'.repeat(2 * 1024 * 1024)); const browseMs = Date.now() - t;"
           " const out = {bytes: buf.byteLength, sha256Match: hex === r.headers.get('x-content-sha256'), ms, jsonRows: rows.length, jsonMs,"
           " png: [img.headers.get('content-type'), blob.size, el.naturalWidth, ihex === img.headers.get('x-content-sha256')], browseValueBytes: bigValue.length, browseMs};"
           " const card = render('Large and binary', out, out.sha256Match, (buf.byteLength / 1048576).toFixed(1) + ' MB in ' + ms + ' ms'); card.append(el); return out", timeout="120")
    ok = isinstance(v, dict)
    check("8 MB binary body, SHA-256 matches the server's", ok and v["bytes"] == 8 * 1024 * 1024 and v["sha256Match"], v)
    check("a 3 MB JSON parses", ok and v["jsonRows"] > 10000, v)
    check("a PNG as a Blob, shown as an image, bytes intact", ok and v["png"][0] == "image/png" and v["png"][2] == 64 and v["png"][3], v)
    check("a 2 MB relay.browse value", ok and v["browseValueBytes"] == 2 * 1024 * 1024, v)
    shot("7-large-binary", "Large and binary: 8 MB checked by SHA-256, a 3 MB JSON, a PNG drawn from a Blob, a 2 MB browse value")

    state = apps_remote("do=state").get("extra", {}).get("native", {})
    check("no hidden pages left after the calls (kept ones closed)", not state.get("pages"), state.get("pages"))
    json.dump(shots_index, open(os.path.join(shots, "index.json"), "w"), indent=1, ensure_ascii=False)
    json.dump({"native": state}, open(os.path.join(shots, "native-state.json"), "w"), indent=1, ensure_ascii=False)
    if server:
        server.terminate()
    report(a, log, checks, "native-helpers")


SHOP = "http://127.0.0.1:8893/index.html"
# Hermes's status posts start with one of these (a tool's emoji, ⚙️ tool_describe, 💾 the self-improvement notice).
STATUS_PREFIXES = ("💾", "⚙️", "📖", "🌐", "👀", "📸", "🧪", "🧾", "👆", "📄", "⌨️", "🤝", "✖️", "↕️", "🖱️", "☑️", "⏎", "⬅️",
                   "📦", "🗂", "📥", "⏪", "✏", "📊", "📱", "💻", "📝", "🔧", "⏰", "✍", "🔍")
ARTICLE = "http://127.0.0.1:8893/article.html"


AGENT_HTML = NATIVE_HTML.replace("<title>Native Helpers</title>", "<title>Agent Bridge</title>").replace(
    "<h1>Native Helpers</h1>", "<h1>Agent Bridge</h1>").replace(
    "console.log('native helpers app', typeof relay.fetch, typeof relay.browse);",
    "window.dataEvents = []; relay.onData((d) => { window.dataEvents.push(d); render('relay:data', d.keys.join(', ')); });\n"
    "console.log('agent bridge app', typeof relay.agent, typeof RelayAgentError);")


def agent_cases(a, base, token, step, log):
    """--agent: relay.agent from a bot app (docs/relay-agent-browser.md, "relay.agent") against the real Hermes worker
    of the bot's profile (its MCP servers, its built-ins, its model for ask); no person in the loop. Needs --udid and
    --profile-home (the bot's Hermes profile: its config is switched for the offline case and restored), and
    --state-db for the tell turns."""
    checks, shots_index = [], []
    shots = a.shots or a.out
    os.makedirs(shots, exist_ok=True)
    tools = os.path.dirname(os.path.abspath(__file__))
    home = os.path.expanduser(a.profile_home)
    config_path = os.path.join(home, "config.yaml")

    def check(label, ok, detail=None):
        checks.append((label, bool(ok)))
        # The detail is printed on a pass too: the measured times and values are the evidence.
        print(("PASS " if ok else "FAIL ") + label + ("" if detail is None else "  -> " + json.dumps(detail, default=str)[:700 if not ok else 300]))

    def shot(name, what):
        path = os.path.join(shots, name + ".png")
        proc = subprocess.Popen(["xcrun", "simctl", "io", a.udid, "screenshot", path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            proc.wait(timeout=25)
        except subprocess.TimeoutExpired:
            what += " (written at the next frame)"
        index_path = os.path.join(shots, "index.json")
        try:
            index = json.load(open(index_path))
        except (OSError, ValueError):
            index = []
        index = [e for e in index if e.get("file") != name + ".png"] + [{"file": name + ".png", "what": what, "at": time.strftime("%Y-%m-%d %H:%M:%S")}]
        json.dump(sorted(index, key=lambda e: e["file"]), open(index_path, "w"), indent=1, ensure_ascii=False)
        shots_index.append(index[-1])
        print("  shot", path)

    def run_remote(*args, timeout="60"):
        out = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid] + list(args), capture_output=True, text=True,
                             env=dict(os.environ, RELAY_REMOTE_TIMEOUT=timeout))
        try:
            return json.loads(out.stdout)
        except ValueError:
            return {"ok": False, "error": out.stderr.strip() or out.stdout.strip()}

    def js(code, timeout="120"):
        r = run_remote("apps", "do=js", "app=" + app_id, "code=" + code, timeout=timeout)
        if not r.get("ok"):
            return {"__error": r.get("error")}
        return r.get("extra", {}).get("value")

    def agent_state():
        return run_remote("apps", "do=state").get("extra", {}).get("agent", {})

    def bot_call(call_id):
        return http(base, token, "GET", PLUGIN + f"/v2/app-calls/{call_id}?wait=0")[1]

    def status_of_bot():
        return http(base, token, "GET", PLUGIN + f"/v2/app-calls/status?app_id={app_id}")[1]

    def open_app():
        r = run_remote("apps", "do=open", "app=" + app_id, timeout="40")
        time.sleep(1.0)
        return r

    def relaunch():
        subprocess.run(["xcrun", "simctl", "terminate", a.udid, "org.relaychat.Relay"], capture_output=True)
        time.sleep(1.5)
        launched = time.time()
        subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
        for _ in range(40):
            time.sleep(1.0)
            if run_remote("agent-browser", "do=state", timeout="5").get("ok"):
                break
        run_remote("agent-browser", "do=frames", "on=1")
        return launched

    def rows_after(after_id, like):
        import sqlite3
        con = sqlite3.connect("file:" + os.path.expanduser(a.state_db) + "?mode=ro", uri=True, timeout=10)
        try:
            return con.execute("select id, session_id, role, content from messages where id > ? and role = 'user' and content like ? order by id",
                               (after_id, like)).fetchall()
        finally:
            con.close()

    def reply_after(row_id, session):
        import sqlite3
        con = sqlite3.connect("file:" + os.path.expanduser(a.state_db) + "?mode=ro", uri=True, timeout=10)
        try:
            return con.execute("select id, content from messages where session_id = ? and id > ? and role = 'assistant' and content != '' "
                               "order by id limit 1", (session, row_id)).fetchall()
        finally:
            con.close()

    def max_row():
        import sqlite3
        con = sqlite3.connect("file:" + os.path.expanduser(a.state_db) + "?mode=ro", uri=True, timeout=10)
        try:
            return con.execute("select coalesce(max(id), 0) from messages").fetchone()[0]
        finally:
            con.close()

    run_remote("agent-browser", "do=frames", "on=1")
    # The app (made once, a new version each run).
    status, listed = http(base, token, "GET", PLUGIN + "/v1/apps?user_id=" + a.user)
    app = next((x for x in listed.get("apps", []) if x.get("name") == "Agent Bridge"), None)
    if not app:
        status, app = http(base, token, "POST", PLUGIN + "/v1/apps", {"user_id": a.user, "channel_id": a.channel, "slug": "agent-bridge",
                                                                    "name": "Agent Bridge", "icon": "🛰️", "color": "#5856d6"})
    app_id = app["id"]
    status, pushed = http(base, token, "POST", PLUGIN + f"/v1/apps/{app_id}/versions",
                          {"files": {"index.html": base64.b64encode(AGENT_HTML.encode()).decode()}, "message": "agent bridge smoke"})
    check("push the Agent Bridge app", status == 200, pushed)
    run_remote("apps", "do=agent-cache-clear")
    r = open_app()
    check("the app opens", r.get("ok"), r)

    # 2. status() and tools(): the plugin answers status without the bot; tools comes from the worker.
    st = js("const s = await relay.agent.status(); render('relay.agent.status()', s, s.online, s.agent); return s;")
    check("status(): the bot's worker is online", isinstance(st, dict) and st.get("agent") == "online" and st.get("online") is True, st)
    t = js("const t = await relay.agent.tools(); const names = t.map(x => x.name); render('relay.agent.tools()', names.slice(0, 12).join('\\n') + '\\n… ' + t.length + ' tools', true, t.length); return t;")
    names = [x.get("name") for x in t] if isinstance(t, list) else []
    check("tools(): MCP tools (mcp__github__…) and read-only built-ins, nothing else", any(n.startswith("mcp__github__") for n in names)
          and "web_search" in names and "terminal" not in names and not any(n.startswith(("client_browser", "relay_app", "delegate", "cronjob")) for n in names),
          names[:60])
    one = js("return await relay.agent.tools('mcp__github__search_repositories');")
    check("tools(name): that tool's JSON schema", isinstance(one, dict) and "query" in json.dumps(one.get("parameters", {})), one)

    # 1. MCP via call: the relaybrowser profile's GitHub MCP, in that profile's scope.
    me = js("const d = await relay.agent.call('mcp__github__get_me', {}, {detail: true}); render('call mcp__github__get_me', {login: d.value.login, public_repos: d.value.details && d.value.details.public_repos, mcp_scope: d.mcp_scope, mcp_connection: d.mcp_connection, adopted: d.mcp_adopted, profile: d.profile, ms: d.ms}); return d;")
    me = me if isinstance(me, dict) else {}
    check("call(mcp__github__get_me) returns the GitHub account", me.get("ok") and (me.get("value") or {}).get("login") == "wowlocal", me)
    check("the call ran in the relaybrowser profile's scope (registry scope = its home; profile relaybrowser)",
          str(me.get("mcp_scope", "")).rstrip("/").endswith("/profiles/relaybrowser") and me.get("profile") == "relaybrowser",
          {k: me.get(k) for k in ("mcp_scope", "mcp_connection", "mcp_adopted", "profile")})
    repos = js("""const d = await relay.agent.call('mcp__github__search_repositories', {query: 'user:wowlocal is:public fork:true', perPage: 8, sort: 'updated'}, {detail: true});
const items = (d.value && (d.value.items || d.value.repositories)) || [];
render('call mcp__github__search_repositories', items.map(r => '★' + (r.stargazers_count ?? r.stars ?? 0) + '  ' + (r.full_name || r.name)).join('\\n'), true, (d.value && d.value.total_count) + ' repos');
return {total: d.value && d.value.total_count, names: items.map(r => r.full_name || r.name), ms: d.ms};""")
    repos = repos if isinstance(repos, dict) else {}
    check("call(mcp__github__search_repositories user:wowlocal) lists the owner's public repos", (repos.get("total") or 0) > 0 and len(repos.get("names") or []) > 0, repos)
    try:
        mac = json.loads(urllib.request.urlopen("https://api.github.com/users/wowlocal", timeout=20).read())
        check("the count matches GitHub's own API on the Mac (public_repos)", repos.get("total") == mac.get("public_repos"),
              {"mcp": repos.get("total"), "api": mac.get("public_repos")})
    except Exception as e:
        print("  (GitHub's API from the Mac:", e, ")")
    # The negative control for the scope: the default profile keeps its github server; with github taken out of the
    # relaybrowser profile's mcp_servers only, the same call must fail (nothing falls back to the default's config).
    default_cfg = open(os.path.expanduser("~/.hermes/config.yaml")).read()
    original = open(config_path).read()
    block = original[original.index("mcp_servers:\n"):] if "mcp_servers:\n" in original else ""
    if block.startswith("mcp_servers:\n  github:") and "\n  github:" in default_cfg:
        try:
            open(config_path, "w").write(original.replace(block, ""))
            control = js("try { await relay.agent.call('mcp__github__get_me', {}); return 'ran'; } catch (e) { render('control: github removed from relaybrowser only', e.message, false, e.code); return {code: e.code, message: e.message}; }")
        finally:
            open(config_path, "w").write(original)
        check("control: github removed from the relaybrowser profile only (the default profile still has it) → the call fails",
              isinstance(control, dict) and control.get("code") in ("tool_not_allowed", "unknown_tool"), control)
        again = js("const d = await relay.agent.call('mcp__github__get_me', {}, {detail: true}); return {ok: d.ok, login: d.value && d.value.login};")
        check("restored: the call works again", isinstance(again, dict) and again.get("login") == "wowlocal", again)
    else:
        print("  (scope control skipped: the profiles' mcp_servers are not as expected)")
    shot("smoke-1-mcp-call", "relay.agent.call: GitHub MCP (get_me, search_repositories user:wowlocal) rendered by the app")

    # 2. A built-in through call; the allowlist.
    ws = js("""const d = await relay.agent.call('web_search', {query: 'Mattermost plugin KV store'}, {detail: true});
const hits = (d.value && d.value.data && d.value.data.web) || [];
render('call web_search', hits.slice(0, 4).map(h => h.title).join('\\n'), d.ok, hits.length + ' results');
const out = {ok: d.ok, hits: hits.length, ms: d.ms};
for (const [name, args] of [['terminal', {command: 'echo hi'}], ['client_browser_open', {url: 'https://example.com'}], ['no_such_tool', {}]]) {
  try { await relay.agent.call(name, args); out[name] = 'ran'; } catch (e) { out[name] = e.code; render('call ' + name, e.message, false, e.code); }
}
return out;""")
    ws = ws if isinstance(ws, dict) else {}
    check("call(web_search): a built-in runs", ws.get("ok") and ws.get("hits", 0) > 0, ws)
    check("terminal and client_browser_open are refused (tool_not_allowed); an unknown tool is unknown_tool",
          ws.get("terminal") == "tool_not_allowed" and ws.get("client_browser_open") == "tool_not_allowed" and ws.get("no_such_tool") == "unknown_tool", ws)
    shot("smoke-2-builtin-and-allowlist", "relay.agent.call: web_search runs; terminal / client_browser_open refused, unknown tool")

    # 3. ask with data from relay.fetch, schema JSON back; then into.
    ask = js("""const r = await relay.fetch('https://api.github.com/users/wowlocal/repos?per_page=30&sort=updated', {credentials: 'omit'});
const repos = (await r.json()).map(x => ({name: x.name, language: x.language, stars: x.stargazers_count, updated: x.updated_at}));
window.__repos = repos;
const schema = {type: 'object', properties: {recent: {type: 'array', items: {type: 'string'}, maxItems: 3}, top_language: {type: 'string'}, count: {type: 'integer'}}, required: ['recent', 'top_language', 'count']};
const d = await relay.agent.ask('Name the 3 most recently updated repos, the most common language, and how many repos there are.', {data: repos, schema: schema, detail: true});
render('ask (data from relay.fetch, schema)', d.value, d.ok, d.model + ' · ' + d.ms + ' ms');
return {value: d.value, model: d.model, ms: d.ms, schema_valid: d.schema_valid, names: repos.map(x => x.name), langs: repos.map(x => x.language)};""")
    ask = ask if isinstance(ask, dict) else {}
    value = ask.get("value") or {}
    langs = [l for l in ask.get("langs") or [] if l]
    common = max(set(langs), key=langs.count) if langs else None
    check("ask(text, {data, schema}) returns JSON in the schema's shape", isinstance(value, dict) and isinstance(value.get("recent"), list)
          and isinstance(value.get("count"), int) and isinstance(value.get("top_language"), str), ask)
    check("the answer is grounded in the fetched data (recent ⊆ names, count = 30 rows, top language right)",
          set(value.get("recent") or []) <= set(ask.get("names") or []) and value.get("count") == len(ask.get("names") or [])
          and (value.get("top_language") or "").lower() == (common or "").lower(),
          {"answer": value, "rows": len(ask.get("names") or []), "common": common})
    shot("smoke-3-ask-schema", "relay.agent.ask over relay.fetch data with a JSON schema: the parsed answer")
    into = js("""window.dataEvents = [];
const d = await relay.agent.ask('One sentence: what kind of projects are these?', {data: window.__repos, into: 'repo_summary', detail: true});
for (let i = 0; i < 40 && !window.dataEvents.some(e => e.keys.includes('repo_summary')); i++) await new Promise(r => setTimeout(r, 250));
const stored = await relay.data('repo_summary');
render('ask … into: repo_summary', stored && stored.value, !!stored, 'relay:data');
return {into: d.into, value: d.value, events: window.dataEvents, stored: stored};""")
    into = into if isinstance(into, dict) else {}
    check("ask(…, {into}) writes the value into the app's data and the page gets relay:data",
          (into.get("into") or {}).get("written") is True and any("repo_summary" in e.get("keys", []) for e in into.get("events") or [])
          and (into.get("stored") or {}).get("value") == into.get("value"), into)
    js("relay.agent.ask('In five words: what is this list?', {data: window.__repos, into: 'late_summary'}).catch(() => {}); return 1;")
    run_remote("apps", "do=close", "app=" + app_id)
    closed_at = time.time()
    late = None
    while time.time() - closed_at < 60 and late is None:
        time.sleep(2)
        _, data = http(base, token, "GET", PLUGIN + f"/v1/apps/{app_id}/data")
        late = (data.get("items") or {}).get("late_summary")
    check("into lands even after the page that asked is gone (the app was closed at once)", late is not None and late.get("value"),
          {"seconds": round(time.time() - closed_at, 1), "item": late})
    open_app()
    shown = js("const d = await relay.data('late_summary'); render('relay.data(late_summary) after reopening', d && d.value, !!d); return d;")
    check("the reopened app reads it with relay.data", isinstance(shown, dict) and shown.get("value") == (late or {}).get("value"), shown)
    shot("smoke-4-into", "ask … into: written while the app was closed, read on reopening")

    # Result cache.
    cache = js("""const a = await relay.agent.call('mcp__github__get_me', {}, {maxAge: 60000, detail: true});
const b = await relay.agent.call('mcp__github__get_me', {}, {maxAge: 60000, detail: true});
render('maxAge cache', {first_ms: a.ms, first_cached: a.cached, second_cached: b.cached, second_age_ms: b.age_ms}, b.cached);
return {a: {cached: a.cached, ms: a.ms, id: a.id}, b: {cached: b.cached, age_ms: b.age_ms, id: b.id}};""")
    cache = cache if isinstance(cache, dict) else {}
    check("maxAge: the same call again answers from the device cache", (cache.get("b") or {}).get("cached") is True
          and (cache.get("a") or {}).get("id") == (cache.get("b") or {}).get("id"), cache)

    # 5. The Mac offline: the profile's app_worker off.
    original = open(config_path).read()
    marker = "    relay_browser:\n"
    try:
        assert marker in original
        open(config_path, "w").write(original.replace(marker, marker + "      app_worker: false\n", 1))
        went = time.time()
        offline = {}
        while time.time() - went < 40:
            offline = status_of_bot()
            if offline.get("agent") == "offline":
                break
            time.sleep(1.0)
        check("with app_worker: false the worker says goodbye: status offline (within one poll)", offline.get("agent") == "offline",
              {"after_s": round(time.time() - went, 1), "status": offline})
        un = js("""const t0 = performance.now(); const out = {};
try { await relay.agent.call('mcp__github__get_me', {}); out.code = 'ran'; } catch (e) { out.code = e.code; out.message = e.message; }
out.ms = Math.round(performance.now() - t0);
try { const s = await relay.agent.status(); out.status = s.agent; } catch (e) { out.status = e.code; }
render('Mac offline', out.message, false, out.code);
return out;""")
        un = un if isinstance(un, dict) else {}
        check("a call while no worker polls fails at once with agent_unavailable", un.get("code") == "agent_unavailable" and (un.get("ms") or 9999) < 1500, un)
        shot("smoke-5-agent-unavailable", "Worker off (the Mac 'offline'): agent_unavailable at once, status offline")
        t_tell = js("const r = await relay.agent.tell('offline_ping', {n: 1}); return r;")
        check("a tell while offline is still accepted (queued for the bot)", isinstance(t_tell, dict) and t_tell.get("queued"), t_tell)
    finally:
        open(config_path, "w").write(original)
    back = time.time()
    online = {}
    while time.time() - back < 40:
        online = status_of_bot()
        if online.get("agent") == "online":
            break
        time.sleep(1.0)
    check("config restored: the worker polls again", online.get("agent") == "online", {"after_s": round(time.time() - back, 1)})

    # 4. tell: a burst is coalesced into one real turn in the DM.
    if a.state_db:
        before = max_row()
        ids = js("""const ids = [];
for (const n of [6, 7, 8]) { const r = await relay.agent.tell('glass_logged', {glasses_today: n, goal: 8}); ids.push(r.id); }
render('tell ×3', ids.join('\\n'), true, 'queued');
return ids;""")
        ids = ids if isinstance(ids, list) else []
        views = []
        for _ in range(30):
            time.sleep(1.0)
            views = [bot_call(i) for i in ids]
            if views and all(v.get("state") == "done" for v in views):
                break
        results = [v.get("result") or {} for v in views]
        check("three tells: delivered and coalesced into one injection", len(results) == 3 and all(r.get("injected") for r in results)
              and all(r.get("coalesced", 0) >= 3 for r in results), views)
        turn = []
        for _ in range(30):
            turn = rows_after(before, "[relay_app]%glass_logged%")
            if turn:
                break
            time.sleep(1.0)
        check("one injected turn holds the three events (not one turn per tell)", len(turn) >= 1
              and all(f'"glasses_today":{n}' in turn[-1][3] for n in (6, 7, 8))
              and sum(1 for t in turn if '"glasses_today":6' in t[3]) == 1, [x[3][:400] for x in turn])
        reply = []
        if turn:
            for _ in range(60):
                reply = reply_after(turn[-1][0], turn[-1][1])
                if reply:
                    break
                time.sleep(1.0)
        check("the bot answered the turn (a real model turn in the DM session)", bool(reply), reply)
        print("  bot's reply to the events:", (reply[0][1] if reply else "")[:300])
        ctx_log = os.path.join(home, "relay_browser", "context.jsonl")
        try:
            lines = [json.loads(l) for l in open(ctx_log).read().splitlines()[-30:]]
            injected = [l for l in lines if l.get("hook") == "pre_llm_call" and l.get("session") == (turn[-1][1] if turn else "")]
            check("the injected turn's actor is the app's person (origin path)", injected and injected[-1].get("actor") == a.user,
                  injected[-1:] if injected else lines[-3:])
        except OSError:
            pass

        # The outbox survives Relay being terminated before the send lands, and is replayed at the next launch.
        before = max_row()
        run_remote("apps", "do=agent-hold", "on=1")
        held = js("const r = await relay.agent.tell('goal_reached', {glasses_today: 8, goal: 8}); render('tell goal_reached (held in the outbox)', r, true); return r;")
        held = held if isinstance(held, dict) else {}
        st = agent_state()
        check("the tell waits in the device's outbox (held: not sent)", any(o.get("id") == held.get("id") for o in st.get("outbox", [])), st.get("outbox"))
        check("the plugin has not seen it", bot_call(held.get("id", "x")).get("error") == "not_found", bot_call(held.get("id", "x")))
        shot("smoke-6-outbox-held", "A tell held in the outbox just before Relay is terminated")
        launched = relaunch()
        delivered = {}
        for _ in range(40):
            delivered = bot_call(held.get("id", "x"))
            if delivered.get("state") == "done":
                break
            time.sleep(1.0)
        check("after the relaunch the outbox replays it: delivered and injected", delivered.get("state") == "done" and (delivered.get("result") or {}).get("injected"),
              {"after_launch_s": round(time.time() - launched, 1), "view": delivered})
        st = agent_state()
        check("the outbox is empty again", not st.get("outbox"), st.get("outbox"))
        turn = []
        for _ in range(30):
            turn = rows_after(before, "[relay_app]%goal_reached%")
            if turn:
                break
            time.sleep(1.0)
        check("the replayed event became a turn in the DM", bool(turn), turn)
        if turn:
            for _ in range(60):
                reply = reply_after(turn[-1][0], turn[-1][1])
                if reply:
                    break
                time.sleep(1.0)
            print("  bot's reply to goal_reached:", (reply[0][1] if reply else "")[:300])
        run_remote("chat", "query=dm:agent-browser")
        time.sleep(3)
        replay_reply = (reply[0][1] if turn and reply else "")[:120]
        shot("smoke-7-outbox-replayed-dm", "The DM after the relaunch. The bot's reply to the replayed goal_reached turn: "
             + (repr(replay_reply) + (" (not posted: [SILENT])" if replay_reply.strip() == "[SILENT]" else "") if replay_reply else "none seen")
             + "; any reply bubble above is from an earlier turn, the event turns' tool progress shows as status bubbles")

    # 6. The presence wake (no model): a wake settles when Relay comes up again.
    status, wake = http(base, token, "POST", PLUGIN + "/v2/wakes", {"user_id": a.user, "channel_id": a.channel})
    wake_id = wake.get("id", "")
    subprocess.run(["xcrun", "simctl", "terminate", a.udid, "org.relaychat.Relay"], capture_output=True)
    time.sleep(3.0)
    st_status, waiting = http(base, token, "GET", PLUGIN + f"/v2/wakes/{wake_id}?wait=1")
    check("a wake registered while Relay is closed stays waiting", status in (200, 201) and st_status == 202 and waiting.get("state") == "waiting", waiting)
    launched = time.time()
    subprocess.run(["xcrun", "simctl", "launch", a.udid, "org.relaychat.Relay"], capture_output=True)
    st_status, woke = http(base, token, "GET", PLUGIN + f"/v2/wakes/{wake_id}?wait=20", timeout=40)
    if st_status == 202:
        st_status, woke = http(base, token, "GET", PLUGIN + f"/v2/wakes/{wake_id}?wait=20", timeout=40)
    check("Relay's launch settles it (present, with the device id)", st_status == 200 and woke.get("state") == "present" and woke.get("device"),
          {"after_launch_s": round(time.time() - launched, 1), "wake": woke})
    for _ in range(30):
        time.sleep(1.0)
        if run_remote("agent-browser", "do=state", timeout="5").get("ok"):
            break
    run_remote("agent-browser", "do=frames", "on=1")
    json.dump(shots_index, open(os.path.join(shots, "smoke-agent-shots.json"), "w"), indent=1, ensure_ascii=False)
    report(a, log, checks, "agent")


def person_token(username):
    """The person's own session (their posts in shared channels): RELAY_PERSON_MM_TOKEN, else a login with the dev
    server's seeded password (infra/dev-server/.env, SEED_USER_PASSWORD). Never printed."""
    if os.environ.get("RELAY_PERSON_MM_TOKEN"):
        return os.environ["RELAY_PERSON_MM_TOKEN"]
    env_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "infra", "dev-server", ".env")
    env = dict(l.strip().split("=", 1) for l in open(env_path) if "=" in l and not l.startswith("#"))
    req = urllib.request.Request(os.environ["RELAY_BROWSER_MM_URL"].rstrip("/") + "/api/v4/users/login", method="POST",
                                 data=json.dumps({"login_id": username, "password": env["SEED_USER_PASSWORD"]}).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return r.headers["Token"]


def context_cases(a, base, token, step, log):
    """--context: browsing context (docs/relay-agent-browser.md, "Browsing context") with the real bot (a model) in
    the DM: what it is told when the person asks after browsing, and what it is not told."""
    checks, shots_index, transcripts = [], [], []
    shots = a.shots or a.out
    os.makedirs(shots, exist_ok=True)
    tools = os.path.dirname(os.path.abspath(__file__))
    ptoken = person_token(a.person)
    _, me = http(base, token, "GET", "/api/v4/users/me")
    bot_id, bot_name = me.get("id"), me.get("username")

    def check(label, ok, detail=None):
        checks.append((label, bool(ok)))
        print(("PASS " if ok else "FAIL ") + label + ("" if ok or detail is None else "  -> " + json.dumps(detail, ensure_ascii=False)[:700]))

    def shot(name, what):
        path = os.path.join(shots, name + ".png")
        screenshot(a.udid, path)
        shots_index.append({"file": name + ".png", "what": what, "at": time.strftime("%Y-%m-%d %H:%M:%S")})

    def axe(*args):
        return subprocess.run([a.axe, *args, "--udid", a.udid], capture_output=True, text=True)

    def raw(*args, timeout="30"):
        out = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid] + list(args), capture_output=True, text=True,
                             env=dict(os.environ, RELAY_REMOTE_TIMEOUT=timeout))
        try:
            return json.loads(out.stdout)
        except ValueError:
            return {"ok": False, "error": out.stderr.strip() or out.stdout.strip()}

    def ab(what, *args):
        """agent-browser do=<what> (with key=value args): the coordinator's state (+ browsing for the context ones)."""
        r = raw("agent-browser", "do=" + what, *args)
        if not r.get("ok"):
            print(f"  debug remote do={what}: {r.get('error')}")
        return r.get("extra", {})

    def browsing():
        return ab("context").get("browsing", {})

    def latest_post(channel, user_id, tok, since):
        status, posts = http(base, tok, "GET", f"/api/v4/channels/{channel}/posts?since={since}")
        mine = [p for p in (posts.get("posts") or {}).values() if p.get("user_id") == user_id and p.get("create_at", 0) >= since]
        return max(mine, key=lambda p: p["create_at"]) if mine else None

    def ask(text, label, quiet=25.0, limit=300.0):
        """Sends `text` from the person's composer in the bot's DM and waits for the bot's answer; (post, replies)."""
        raw("chat", "query=dm:" + bot_name)
        time.sleep(1.2)
        since = int(time.time() * 1000) - 500
        raw("send", "text=" + text)
        post = None
        for _ in range(20):
            post = latest_post(a.channel, a.user, token, since)
            if post:
                break
            time.sleep(0.5)
        seen, last_change, began = {}, time.time(), time.time()
        while time.time() - began < limit:
            status, posts = http(base, token, "GET", f"/api/v4/channels/{a.channel}/posts?since={since}")
            for p in (posts.get("posts") or {}).values():
                if p.get("user_id") == bot_id and seen.get(p["id"]) != (p.get("update_at"), p["message"]):
                    seen[p["id"]] = (p.get("update_at"), p["message"])
                    last_change = time.time()
            if seen and time.time() - last_change > quiet:
                break
            time.sleep(2.0)
        status, posts = http(base, token, "GET", f"/api/v4/channels/{a.channel}/posts?since={since}")
        replies = sorted((p for p in (posts.get("posts") or {}).values() if p.get("user_id") == bot_id), key=lambda p: p["create_at"])
        # Hermes's own status posts (tool progress, the self-improvement notice) are not the answer: it goes last.
        answers = [p for p in replies if not p["message"].lstrip().startswith(STATUS_PREFIXES)]
        replies = [p for p in replies if p not in answers] + answers
        ctx = ((post or {}).get("props") or {}).get("relay_context")
        transcripts.append({"label": label, "asked": text, "post_id": (post or {}).get("id"), "relay_context": ctx,
                            "replies": [p["message"] for p in replies]})
        print(f"\n[{label}] carol: {text}\n  relay_context: {json.dumps(ctx, ensure_ascii=False)[:600]}")
        for p in replies:
            print("  bot:", p["message"][:700].replace("\n", " / "))
        return post or {}, [p["message"] for p in replies]

    def api_content(post_id):
        """The turn's user row in the bot's state.db (read-only): content and api_content (what the model got)."""
        if not a.state_db or not post_id:
            return None
        import sqlite3
        db = sqlite3.connect("file:" + a.state_db + "?mode=ro", uri=True)
        try:
            row = db.execute("select session_id, content, api_content from messages where platform_message_id = ? and role = 'user' order by id desc limit 1", (post_id,)).fetchone()
        finally:
            db.close()
        return {"session_id": row[0], "content": row[1], "api_content": row[2]} if row else None

    def events():
        return ab("state").get("events", [])

    # 0. A clean start: no browsing history. The bot's session goes on (its /new asks for a confirmation), so the
    # pages get an address of their own per run: a page the session was told about before is not told again.
    ab("clear-history")
    run = "?run=%d" % int(time.time())
    article, dynamic = ARTICLE + run, SITE + "/dynamic" + run
    b = browsing()
    check("Clear browsing history empties the device's context (no visits, kept pages or descriptor)",
          not b.get("visits") and not b.get("snapshots") and not b.get("descriptor"), b)

    # 1. "What is this?" after browsing a page in Relay's browser (the Browser tile, typed address, closed).
    raw("apps", "do=tab")
    time.sleep(1.0)
    axe("tap", "--id", "relay-apps-browser")
    time.sleep(1.8)
    axe("type", article)
    axe("key", "40")
    time.sleep(4.0)
    shot("1a-browser-article", "The person browses a page in Relay's browser (Browser tile, the address typed with AXe)")
    b = browsing()
    visits = b.get("visits") or []
    check("the visit is recorded (address, title, driven by the person)",
          visits and visits[-1]["url"].startswith(ARTICLE) and "Lumen" in visits[-1]["title"] and visits[-1]["driver"] == "person", visits[-1:] if visits else b)
    axe("tap", "-x", "37", "-y", "102")
    time.sleep(2.0)
    b = browsing()
    check("closing the browser keeps the page's text (snapshot, reason close)",
          any(s["url"].startswith(ARTICLE) and s["reason"] == "close" and s["chars"] > 300 for s in b.get("snapshots") or []), b.get("snapshots"))
    post, replies = ask("what is this?", "1-whats-this")
    ctx = (post.get("props") or {}).get("relay_context") or {}
    check("the DM post carries props.relay_context with the page (url, title, closed, the person)",
          (ctx.get("page") or {}).get("url", "").startswith(ARTICLE) and "Lumen" in (ctx.get("page") or {}).get("title", "")
          and ctx["page"].get("state") == "closed" and ctx["page"].get("driver") == "person", ctx)
    turn1 = api_content(post.get("id"))
    check("the turn's api_content (state.db) has the <relay_context> note naming the page",
          turn1 and "<relay_context" in (turn1.get("api_content") or "") and article in turn1["api_content"], turn1)
    final = (replies[-1] if replies else "").lower()
    check("the bot answers about that page without being told the URL (Lumen K-7 kettle review)",
          "lumen" in final or "k-7" in final, replies[-1:] if replies else None)
    shot("1b-chat-whats-this", "The DM: “what is this?” and the bot's answer about the page just browsed")

    # 3. Delta only: a second question with no new browsing.
    post2, replies2 = ask("who wrote it, and what is its one flaw?", "3-delta")
    ctx2 = (post2.get("props") or {}).get("relay_context")
    check("a second question with no new browsing carries no relay_context", ctx2 is None, ctx2)
    turn2 = api_content(post2.get("id"))
    check("…and its turn adds no note (no <relay_context> in api_content)",
          turn2 is not None and "<relay_context" not in (turn2.get("api_content") or ""), turn2)
    final2 = (replies2[-1] if replies2 else "").lower()
    check("the bot still answers from the page (Mira Okafor; the hinge)", "okafor" in final2 and "hinge" in final2, replies2[-1:] if replies2 else None)
    shot("3-chat-delta", "The second question: no new context attached, the bot answers from the page it read")
    json.dump({"turn1": turn1, "turn2": turn2}, open(os.path.join(shots, "api-content-delta.json"), "w"), indent=1, ensure_ascii=False)

    # 2. Minimize, then ask: the minimized live page (snapshot or page_text), and open reuses that browser.
    ab("browse", "url=" + dynamic)
    time.sleep(3.5)
    ab("select", "text=Kettle $41")
    shot("2a-dynamic-selected", "A page built by JavaScript (prices), “Kettle $41” selected")
    ab("minimize")
    time.sleep(2.0)
    shot("2b-minimized", "The person minimized the browser (it stays live at the bottom)")
    b = browsing()
    check("minimizing keeps the page (reason minimize) with the selection; the browser counts as minimized",
          b.get("liveState") == "minimized" and any("/dynamic" in s["url"] and s["reason"] == "minimize" and s["selection"] == "Kettle $41" for s in b.get("snapshots") or []), b)
    post3, replies3 = ask("How much is the thing I selected, and which item on that page is the cheapest?", "2-minimized")
    ctx3 = (post3.get("props") or {}).get("relay_context") or {}
    check("the post says the page is minimized, with the selection",
          (ctx3.get("page") or {}).get("state") == "minimized" and (ctx3.get("page") or {}).get("selection") == "Kettle $41", ctx3)
    final3 = (replies3[-1] if replies3 else "").lower()
    check("the bot answers from the minimized live page ($41; Spoon is the cheapest)", "41" in final3 and "spoon" in final3, replies3[-1:] if replies3 else None)
    ev = [e for e in events() if e.startswith("page_text")]
    print("  page_text events:", ev[-3:])
    shot("2c-chat-minimized", "The DM: the bot answers about the minimized page")
    st = ab("state")
    pending = background(lambda: step("open", {"url": SHOP}, timeout=60))
    for _ in range(40):
        if not pending.alive():
            break
        if ab("state").get("consentVisible"):
            ab("allow")
        time.sleep(1.0)
    r = pending.join(60) or {}
    st2 = ab("state")
    if st2.get("offscreen"):
        # docs/relay-agent-offscreen.md: the bot's open goes to its own page on the stage; the person's minimized
        # browser stays where they put it.
        check("offscreen: open uses the bot's own page on the stage; the person's minimized browser stays minimized",
              r.get("ok") and st2.get("stage") == "offscreen" and st2.get("browsersOnStack") == 0 and st2.get("browsersMinimized") == 1,
              {"after": {k: st2.get(k) for k in ("stage", "browsersOnStack", "browsersMinimized", "url")}, "result": r.get("error")})
    else:
        check("open reuses the minimized browser (it comes back on top; no second browser)",
              r.get("ok") and st2.get("browsersOnStack") == 1 and st2.get("browsersMinimized") == 0
              and any("maximized the minimized browser" in e for e in st2.get("events", [])), {"before": {k: st.get(k) for k in ("browsersOnStack", "browsersMinimized")}, "after": {k: st2.get(k) for k in ("browsersOnStack", "browsersMinimized", "url")}, "result": r.get("error")})
    shot("2d-open-reused", "The bot's open on the minimized browser: the same browser back on top, now on the shop")
    b = browsing()
    check("the bot's navigation is recorded as driven by the bot", (b.get("visits") or [{}])[-1].get("driver") == "bot", (b.get("visits") or [])[-1:])
    step("close", {})
    time.sleep(1.5)
    if st2.get("offscreen") and ab("state").get("browsersMinimized"):
        # Offscreen, close closed the bot's page only: the person's minimized browser is closed as they would.
        ab("maximize")
        time.sleep(1.5)
        ab("close-browser")
        time.sleep(1.5)

    # 4. App context: asking right after using a bot app.
    status, listed = http(base, token, "GET", PLUGIN + "/v1/apps?user_id=" + a.user)
    app = next((x for x in listed.get("apps", []) if x.get("head")), None)
    if app:
        raw("apps", "do=open", "app=" + app["id"], timeout="30")
        time.sleep(2.5)
        shot("4a-app", f"The person uses a bot app ({app['name']})")
        raw("apps", "do=close", "app=" + app["id"])
        time.sleep(1.5)
        post4, replies4 = ask("What was I just using in Relay?", "4-app")
        ctx4 = (post4.get("props") or {}).get("relay_context") or {}
        check("the post names the app (id, name, closed)", (ctx4.get("app") or {}).get("id") == app["id"] and (ctx4.get("app") or {}).get("open") is False, ctx4)
        final4 = (replies4[-1] if replies4 else "").lower()
        check(f"the bot mentions the app ({app['name']})", app["name"].lower() in final4, replies4[-1:] if replies4 else None)
        shot("4b-chat-app", "The DM: the bot knows which app the person just used")
    else:
        check("a pushed bot app exists for the app-context case (run --apps or --native-helpers first)", False)

    # 5. A shared channel and a DM with a person get no browsing context.
    _, pme = http(base, ptoken, "GET", "/api/v4/users/me")
    for query, what in (("ios", "a shared channel (ios)"), ("dm:alice", "a DM with a person (alice)")):
        raw("chat", "query=" + query)
        time.sleep(1.2)
        since = int(time.time() * 1000) - 500
        raw("send", "text=(browsing-context test: please ignore)")
        time.sleep(1.5)
        # The person's newest post anywhere since `since`, read with their own session.
        status, chans = http(base, ptoken, "GET", "/api/v4/users/me/channels")
        newest = None
        for c in chans if isinstance(chans, list) else []:
            if c.get("last_post_at", 0) >= since:
                p = latest_post(c["id"], pme["id"], ptoken, since)
                if p and (newest is None or p["create_at"] > newest["create_at"]):
                    newest = p
        props = (newest or {}).get("props") or {}
        check(f"no relay_context in {what}", newest is not None and "relay_context" not in props, {"post": (newest or {}).get("id"), "props": props})
        transcripts.append({"label": "5-" + query, "post_id": (newest or {}).get("id"), "props": props})
        if query == "ios":
            shot("5-shared-channel", "A post in a shared channel: no browsing context attached")

    # 6. Clear Browsing History (the browser's menu, real touches) and what the next post carries.
    ab("browse", "url=" + ARTICLE)
    time.sleep(3.0)
    b = browsing()
    check("browsing again is recorded", any(v["url"].startswith(ARTICLE) for v in b.get("visits") or []), b.get("visits"))
    # The browser's ⋯ button (top right on the 402 pt wide simulator), then the menu item by its label.
    axe("tap", "-x", "362", "-y", "102")
    time.sleep(1.2)
    shot("6a-menu", "The browser's menu with “Clear Browsing History”")
    r = axe("tap", "--label", "Clear Browsing History")
    used_menu = r.returncode == 0
    time.sleep(1.5)
    if not used_menu:
        print("  AXe could not tap the menu item:", r.stderr.strip()[:200], "— clearing through the debug remote")
        ab("clear-history")
    shot("6b-cleared", "After Clear Browsing History: the confirmation")
    b = browsing()
    check("Clear Browsing History (the menu, real touch: %s) empties visits, kept pages and descriptor" % used_menu,
          not b.get("visits") and not b.get("snapshots") and not b.get("descriptor"), b)
    ab("close-browser")
    time.sleep(1.5)
    b = browsing()
    check("closing the page that was open at the clear keeps nothing of it", not b.get("snapshots") and not b.get("visits"), b)
    r = step("page_text", {}, timeout=30)
    check("page_text then has nothing to read (unknown_page)", r.get("error") == "unknown_page", r)
    post6, replies6 = ask("Anything new I looked at?", "6-after-clear")
    check("the next DM post carries no relay_context", "relay_context" not in (post6.get("props") or {}), post6.get("props"))
    shot("6c-chat-after-clear", "The DM after the clear: nothing attached")

    json.dump(shots_index, open(os.path.join(shots, "index.json"), "w"), indent=1, ensure_ascii=False)
    json.dump(transcripts, open(os.path.join(shots, "transcripts.json"), "w"), indent=1, ensure_ascii=False)
    report(a, log, checks, "context")


if __name__ == "__main__":
    main()
