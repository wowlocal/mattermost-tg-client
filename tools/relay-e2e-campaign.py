#!/usr/bin/env python3
"""Full integration campaign for the Relay Agent Browser (docs/relay-agent-browser.md, "End-to-end campaign"):
the person's requests are typed into a real Relay DM on the simulator with AXe, the real Hermes `relaybrowser`
profile and its model choose the tools, and Relay's WebKit browser works on real public websites.

    AXE=<AXe binary> RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN_FILE=<bot token file> \\
    tools/relay-e2e-campaign.py --udid <sim> --user <person id> --channel <DM id> --state-db <profile>/state.db \\
        --shots <dir> [--only 1,2a,3] [--fresh]

Nothing here talks to the bot except through the person's composer: the script types each request with AXe
(tap the composer, type, tap Send; "/" commands confirm Relay's "Send as Message"), waits for the bot's turn to
end (read-only from the profile's state.db), and answers on the phone what the person would answer, with AXe
touches: the permission sheet, the code sheet, sign-ins on the site the bot handed over, Done, Take over and Give
back. The debug remote (tools/relay-remote.py) is used only to read the device's state, to navigate back to the
DM, and for setup (clearing the saved permission, relaunching the app is simctl).

Each scenario records: what was asked, the bot's replies (posts), its tool trajectory with times (state.db), the
device's events (permission prompts, code sheets, hand-overs, the bar), automatic checks and screenshots (files
s<id>-*.png with index.json). Results are merged into <shots>/results.json, so scenarios can be rerun one at a time.
The grade (pass / partial / fail) is decided by reading the evidence; the checks are what a rerun compares.

Scenarios (the campaign plan): 1 saucedemo cheapest item + hand-over sign-in; 2a-2f the-internet (hovers,
dynamic loading, iframe editor, slider, dropdown, checkboxes); 3 Wikipedia research with sources; 4 Take over
mid-task; 5 browsing context (browsed by the person, minimized); 6a water tracker + two changes, 6b live dashboard
(relay.fetch), 6c relay.browse of a JavaScript-built page; 7 count links with JavaScript (eval: the code sheet, then
the site grant); 8a relaunch mid-task, 8b WebSocket reconnect mid-task, 8c /stop mid-task (carol swipes the browser
down to reach the chat); 9 Always Allow across a relaunch; 10 an HTTP sign-in dialog (the-internet's Basic Auth, with
the credentials its home page shows); 11 "open github com" goes to the phone; 12 an app built through the DM that
calls the bot's GitHub MCP with relay.agent.call and summarises with relay.agent.ask (checked against `gh` on the
Mac); 13 the presence wake (Relay terminated right after carol's request, the bot gets client_unavailable and
registers a wake, Relay relaunched, the bot continues by itself); 14 a widget for an existing app through the DM
(carol asks for a water widget with a log-a-glass button; the bot writes relay.json and the widget and pushes; the tab
shows it; carol's real tap on its button logs a glass in the app's own storage; the app opened from the widget shows
it); 15 a Telegram-format poll widget in the DM (docs/relay-telegram-widgets.md: the bot posts it with
relay_widget_post, Relay draws it natively, carol's real tap votes through the ask handler, "add Burgers" changes the
same message with relay_widget_update; checks that the bot used no terminal or file tools, that carol got no approval
prompt, and reports the turn times); 16 (offscreen) the bot researches Wikipedia in carol's Relay browser while
she keeps writing in another DM (CAMPAIGN_OTHER_CHAT, a debug remote `chat` query, default dm:dave): no browser is
pushed, the chip shows the work; 17 (offscreen) a login wall on the session test site (127.0.0.1:8894/account): the bot
hands over with a message of its own, carol taps the chip, signs in under the request card and taps Done, the bot
reads the balance; 18 (parallel tasks) carol asks in two threads of the DM at the same moment about two nonce pages
(tools/relay-agent-tasks-sites.py), and the two tasks run side by side on two pages. 4b (Take over while the bot's open runs) is not in the default order: the open
is usually over before the harness sees it.

Setup that is not the bot's behaviour: emptying saucedemo's cart (an eval answered through the debug remote),
forgetting the saved permission before scenarios 1 and 9, closing the browser before 7, 9 and 10. Hermes asks in the
chat before the bot runs some of its own local commands; carol answers those there ("/approve session").
"""
import zlib
import argparse, json, os, re, sqlite3, subprocess, sys, threading, time, urllib.error, urllib.request

TOOLS = os.path.dirname(os.path.abspath(__file__))
BUNDLE = "org.relaychat.Relay"
PLUGIN = "/plugins/org.relaychat.browser"
STATUS_PREFIXES = ("💾", "⚙️", "📖", "🌐", "👀", "📸", "🧪", "🧾", "👆", "📄", "⌨️", "🤝", "✖️", "↕️", "🖱️", "☑️", "⏎",
                   "⬅️", "📦", "🗂", "📥", "⏪", "✏", "📊", "📱", "💻", "📝", "🔧", "⏰", "✍", "🔍", "🔎", "📚", "⚡", "🐍",
                   "🧠", "⏳", "💭", "✨ Session reset", "⚠️ **Confirm")

A = None          # parsed arguments
TOKEN = ""        # the bot's token (never printed)
BOT_ID = ""
BOT_NAME = ""


# ---------------------------------------------------------------------------------------------------------- plumbing

def http(method, path, body=None, timeout=30, token=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(A.base.rstrip("/") + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + (token or TOKEN), "Content-Type": "application/json"})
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
        return 0, {"error": str(e)[:200]}


_remote_lock = threading.Lock()


def remote(*args, timeout="20"):
    """One debug-remote call (serialised: the remote has one command file)."""
    with _remote_lock:
        out = subprocess.run([sys.executable, os.path.join(TOOLS, "relay-remote.py"), A.udid] + list(args),
                             capture_output=True, text=True, env=dict(os.environ, RELAY_REMOTE_TIMEOUT=timeout))
    try:
        return json.loads(out.stdout)
    except ValueError:
        return {"ok": False, "error": (out.stderr or out.stdout).strip()[:300]}


def state():
    began = time.time()
    r = remote("agent-browser", "do=state")
    if not r.get("ok"):
        print(f"    (debug remote: no state after {time.time() - began:.1f} s: {short(r.get('error'), 120)})")
    return r.get("extra", {})


def axe(*args):
    return subprocess.run([A.axe, *[str(x) for x in args], "--udid", A.udid], capture_output=True, text=True)


def axe_py(*args, timeout=60):
    """tools/relay-axe.py (labels, OCR taps)."""
    return subprocess.run([sys.executable, os.path.join(TOOLS, "relay-axe.py"), A.udid, *[str(x) for x in args]],
                          capture_output=True, text=True, env=dict(os.environ, AXE=A.axe), timeout=timeout)


def ui_elements():
    out = axe("describe-ui").stdout
    found = []

    def walk(n):
        found.append(n)
        for c in n.get("children") or []:
            walk(c)
    try:
        for n in json.loads(out or "[]"):
            walk(n)
    except ValueError:
        pass
    return found


def element(identifier=None, label=None, prefix=False):
    for n in ui_elements():
        if identifier and n.get("AXUniqueId") == identifier:
            return n["frame"]
        text = n.get("AXLabel") or ""
        if label and (text == label or (prefix and text.startswith(label))):
            return n["frame"]
    return None


def tap_frame(f, hold=None):
    x, y = f["x"] + f["width"] / 2, f["y"] + f["height"] / 2
    if hold:
        return axe("touch", "-x", x, "-y", y, "--down", "--up", "--delay", hold)
    return axe("tap", "-x", x, "-y", y)


def tap(identifier=None, label=None, text=None, prefix=False, hold=None):
    """A real touch on an element found by accessibility id or label, else by its text on screen (OCR)."""
    f = element(identifier, label, prefix) if (identifier or label) else None
    if f:
        tap_frame(f, hold)
        return True
    if text:
        return axe_py("tap-text", text).returncode == 0
    return False


# -------------------------------------------------------------------------------------------------------- evidence

def load_json(name, default):
    try:
        return json.load(open(os.path.join(A.shots, name)))
    except (OSError, ValueError):
        return default


def save_json(name, value):
    json.dump(value, open(os.path.join(A.shots, name), "w"), indent=1, ensure_ascii=False)


def shot(scn, name, what):
    fname = f"s{scn}-{name}.png"
    path = os.path.join(A.shots, fname)
    # A headless simulator captures on a display refresh: main() keeps frames coming (debug remote `frames`).
    proc = subprocess.Popen(["xcrun", "simctl", "io", A.udid, "screenshot", path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        proc.wait(timeout=20.0)
    except subprocess.TimeoutExpired:
        print(f"    shot {fname}: no frame within 20 s, it is written when one comes")
        what += " (written at the next frame)"
    index = [e for e in load_json("index.json", []) if e.get("file") != fname]
    index.append({"file": fname, "scenario": scn, "what": what, "at": time.strftime("%Y-%m-%d %H:%M:%S")})
    index.sort(key=lambda e: e["file"])
    save_json("index.json", index)
    print(f"    shot {fname}: {what}")
    return path


def db_rows(sql, params=()):
    con = sqlite3.connect("file:" + A.state_db + "?mode=ro", uri=True, timeout=10)
    try:
        return con.execute(sql, params).fetchall()
    finally:
        con.close()


def short(value, n=160):
    s = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
    s = re.sub(r"\s+", " ", s or "")
    return s if len(s) <= n else s[:n] + "…"


def trajectory(session, from_id, to_id=None):
    """The session's rows from `from_id` on: user turns, tool calls (args), tool results, assistant texts."""
    rows = db_rows("select id, role, tool_calls, tool_name, content, timestamp from messages where session_id = ? and id >= ? and role in ('user', 'assistant', 'tool')"
                   + (" and id <= ?" if to_id else "") + " order by id", (session, from_id) + ((to_id,) if to_id else ()))
    out, t0 = [], rows[0][5] if rows else 0
    for rid, role, calls, tname, content, ts in rows:
        t = round(ts - t0, 1)
        if role == "assistant" and calls:
            try:
                for c in json.loads(calls):
                    fn = c.get("function") or {}
                    inner = None
                    if fn.get("name") == "tool_call":
                        # Hermes's deferred tools: tool_call {"calls": [{"name", "arguments"}, …]} runs the real ones.
                        try:
                            inner = json.loads(fn.get("arguments") or "{}").get("calls")
                        except ValueError:
                            inner = None
                    for sub in inner or [{"name": fn.get("name"), "arguments": fn.get("arguments")}]:
                        out.append({"t": t, "id": rid, "kind": "call", "tool": sub.get("name"), "args": short(sub.get("arguments"), 220)})
            except ValueError:
                out.append({"t": t, "id": rid, "kind": "call", "tool": "?", "args": short(calls)})
            if content and content.strip():
                out.append({"t": t, "id": rid, "kind": "say", "text": short(content, 300)})
        elif role == "tool":
            out.append({"t": t, "id": rid, "kind": "result", "tool": tname, "text": short(content, 240)})
        elif role == "assistant":
            out.append({"t": t, "id": rid, "kind": "say", "text": short(content, 600)})
        elif role == "user":
            out.append({"t": t, "id": rid, "kind": "user", "text": short(content, 200)})
    return out


def summarize(traj):
    """open → snapshot → click×2 | (injected) snapshot … — the tools in order, runs collapsed."""
    parts, last, count = [], None, 0

    def flush():
        if last:
            parts.append(last + (f"×{count}" if count > 1 else ""))
    for e in traj:
        if e["kind"] == "user" and parts:
            flush()
            last, count = None, 0
            parts.append("| " + ("[injected] " if e["text"].startswith("[relay_browser]") else "[carol] "))
            continue
        if e["kind"] != "call":
            continue
        name = (e["tool"] or "?").replace("client_browser_", "").replace("relay_app_", "app_")
        if name == last:
            count += 1
        else:
            flush()
            last, count = name, 1
    flush()
    return " → ".join(parts).replace("→ | ", "| ").replace("| → ", "| ")


# ------------------------------------------------------------------------------------------------- the person

class Device:
    """Watches the phone while the bot works and answers what the person would answer (real AXe touches)."""

    def __init__(self, scn, consent="allow", eval_answer="once", on_handover=None):
        self.scn, self.consent, self.eval_answer, self.on_handover = scn, consent, eval_answer, on_handover
        self.events, self.handled, self.bar = [], set(), ""
        self.t0 = time.time()
        self.session, self.row = None, None

    def tool_results(self, name):
        """How many results of tool `name` the bot got in this turn so far (state.db)."""
        if not self.session:
            return 0
        return db_rows("select count(*) from messages where session_id = ? and id > ? and role = 'tool' and tool_name = ?",
                       (self.session, self.row, name))[0][0]

    def note(self, what):
        self.events.append({"t": round(time.time() - self.t0, 1), "event": what})
        print(f"    [{self.events[-1]['t']:6.1f}s] {what}")

    def answer_approvals(self):
        """Hermes asks in the chat before the bot runs some of its own local commands (a heredoc script, …): carol
        answers there as a person would, for the rest of the session (the lead allows answering these)."""
        for p in bot_posts(int(self.t0 * 1000)):
            if "needs your OK" in p["message"] and p["id"] not in self.handled:
                self.handled.add(p["id"])
                flagged = re.search(r"Why it was flagged: (.*)", p["message"])
                self.note("Hermes asked to approve a local command (%s): carol answers /approve session"
                          % (flagged.group(1).strip() if flagged else "?"))
                type_message("/approve session")

    def tick(self):
        began = time.time()
        self.answer_approvals()
        approvals_s = time.time() - began
        st = state()
        if os.environ.get("CAMPAIGN_DEBUG"):
            print(f"    tick {time.time() - self.t0:6.1f}s approvals {approvals_s:.1f}s state {time.time() - began - approvals_s:.1f}s consent={st.get('consentVisible')}", flush=True)
        if not st:
            return st
        bar = st.get("bar") or ""
        if bar != self.bar:
            self.bar = bar
            if bar:
                self.note("bar: " + short(bar, 140))
        if st.get("consentVisible") and "consent" not in self.handled:
            self.handled.add("consent")
            time.sleep(0.8)
            shot(self.scn, "consent", "The permission sheet: " + short(st.get("consentPrompt") or "", 120))
            if self.consent == "always":
                f = element("relay-agent-card-allow") or element("relay-agent-consent-allow") or element(label="Allow")
                ok = False
                if f:
                    tap_frame(f, hold="1.2")
                    time.sleep(1.0)
                    shot(self.scn, "consent-menu", "Touch and hold Allow: the Always Allow menu")
                    ok = tap(label="Always Allow ", prefix=True)
                self.note("consent: Always Allow (AXe hold + menu)" if ok else "consent: Always Allow menu NOT found")
            elif self.consent == "deny":
                tap("relay-agent-card-deny") or tap("relay-agent-consent-deny", text="Don't Allow")
                self.note("consent: Don't Allow (AXe)")
            else:
                ok = tap("relay-agent-card-allow") or tap("relay-agent-consent-allow", label="Allow", text="Allow")
                self.note("consent: Allow (AXe)" + ("" if ok else " — NOT found"))
            time.sleep(1.0)
            self.handled.discard("consent")
        if st.get("evalPromptVisible") and "eval" not in self.handled:
            self.handled.add("eval")
            time.sleep(0.8)
            if element("relay-agent-card-eval-review"):
                # Offscreen: the code card first; Review opens the code sheet.
                shot(self.scn, "eval-card", "The code card: " + short(st.get("evalPrompt") or "", 140))
                tap("relay-agent-card-eval-review")
                time.sleep(1.5)
            shot(self.scn, "eval-sheet", "The code sheet: " + short(st.get("evalPrompt") or "", 140))
            ident = {"once": "relay-agent-eval-once", "site": "relay-agent-eval-site", "deny": "relay-agent-eval-deny"}[self.eval_answer]
            ok = tap(ident)
            self.note(f"eval sheet: {self.eval_answer} (AXe)" + ("" if ok else " — NOT found"))
            time.sleep(1.0)
            self.handled.discard("eval")
        hid = st.get("handOverId") or ""
        if st.get("handedOver") and hid and hid not in self.handled:
            self.handled.add(hid)
            self.note("hand-over: " + short(st.get("handOverMessage") or st.get("bar") or "", 160))
            time.sleep(1.5)
            if st.get("stage") == "offscreen":
                # The chip asks for attention wherever carol is; she taps it to see the page and the request card.
                shot(self.scn, "attention", "The bot needs carol: the chip's attention state over " + str(st.get("top")))
                tap("relay-agent-chip")
                time.sleep(2.0)
                st = state()
                self.note("request card: " + short(st.get("requestCard") or "", 200))
            shot(self.scn, "handover", "The bot handed the page over: " + short(st.get("requestCard") or st.get("bar") or "", 100))
            if self.on_handover:
                self.on_handover(self, st)
        return st


def minimize_browser():
    """The person swipes the browser sheet down (AXe): it stays live in the bar at the bottom."""
    axe("swipe", "--start-x", 200, "--start-y", 70, "--end-x", 200, "--end-y", 760, "--duration", 0.4)
    time.sleep(1.5)


def go_to_dm():
    """The DM on top: a browser the bot left on top is swiped down (minimized) the way the person would; then the
    DM (navigation through the debug remote when another screen is on top)."""
    st = state()
    if st.get("top") == "ChatControllerImpl" and not st.get("browsersOnStack"):
        # A chat is on top, but not necessarily the bot's (scenario 16 has carol write in another DM, and a smoke run
        # may have left one): open the bot's DM by name every time.
        remote("chat", "query=dm:" + BOT_NAME)
        time.sleep(1.0)
        return
    if st.get("browsersOnStack"):
        minimize_browser()
        st = state()
        if st.get("browsersOnStack"):
            remote("agent-browser", "do=minimize")
            time.sleep(1.5)
    if state().get("top") != "ChatControllerImpl":
        remote("chat", "query=dm:" + BOT_NAME)
        time.sleep(1.5)


def post_by_person(since):
    _, posts = http("GET", f"/api/v4/channels/{A.channel}/posts?since={since}")
    mine = [p for p in (posts.get("posts") or {}).values() if p.get("user_id") == A.user and p.get("create_at", 0) >= since]
    return max(mine, key=lambda p: p["create_at"]) if mine else None


def type_message(text):
    """Types `text` into the DM's composer with AXe and taps Send; returns the person's post (with its props)."""
    go_to_dm()
    since = int(time.time() * 1000) - 500
    composer = element(label="Start ")
    if composer:
        tap_frame(composer)
    else:
        axe("tap", "-x", 200, "-y", 837)
    time.sleep(0.8)
    axe("type", text)
    time.sleep(0.6)
    f = element(label="Send")
    tap_frame(f) if f else axe("tap", "-x", 353, "-y", 826)
    if text.startswith("/"):
        time.sleep(2.0)
        axe_py("tap-text", "Send as Message")
    for _ in range(30):
        p = post_by_person(since)
        if p:
            return p
        time.sleep(0.5)
    print("    !! the person's post did not arrive")
    return None


def bot_posts(since):
    _, posts = http("GET", f"/api/v4/channels/{A.channel}/posts?since={since}")
    return sorted((p for p in (posts.get("posts") or {}).values() if p.get("user_id") == BOT_ID), key=lambda p: p["create_at"])


def user_row(post_id, device=None, limit=90):
    """(row id, session id, timestamp) of the turn the post started, once the gateway stored it."""
    began = time.time()
    while time.time() - began < limit:
        rows = db_rows("select id, session_id, timestamp from messages where platform_message_id = ? and role = 'user' order by id desc limit 1", (post_id,))
        if rows:
            return rows[0]
        if device:
            device.tick()
        time.sleep(1.5)
    return None


def wait_idle(session, after_id, device=None, quiet=15.0, limit=900.0, until=None):
    """Waits until the session's newest row is the assistant's final text (no tool call) and nothing changed for
    `quiet` seconds, answering the phone meanwhile; `until(rows)` may end the wait early. Returns the newest id."""
    began, last_sig, last_change = time.time(), None, time.time()
    newest = after_id
    while time.time() - began < limit:
        if device:
            device.tick()
        rows = db_rows("select id, role, tool_calls, content from messages where session_id = ? and id > ? and role in ('user', 'assistant', 'tool') order by id", (session, after_id))
        sig = (len(rows), rows[-1][0] if rows else None)
        if sig != last_sig:
            last_sig, last_change = sig, time.time()
        if rows:
            newest = rows[-1][0]
        if until and until(rows):
            return newest
        final = rows and rows[-1][1] == "assistant" and not rows[-1][2] and (rows[-1][3] or "").strip()
        if final and time.time() - last_change > quiet:
            return newest
        time.sleep(1.0)
    print("    !! the turn did not end within %.0f s" % limit)
    return newest


def wait_injected(session, after_id, device=None, limit=600.0):
    """Waits for the plugin's injected turn ([relay_browser] …) after `after_id`; returns its row id."""
    began = time.time()
    while time.time() - began < limit:
        if device:
            device.tick()
        rows = db_rows("select id from messages where session_id = ? and id > ? and role = 'user' and content like '[relay_browser]%' order by id limit 1", (session, after_id))
        if rows:
            return rows[0][0]
        time.sleep(2.0)
    return None


class Scenario:
    def __init__(self, scn, title):
        self.scn, self.title, self.t0 = scn, title, time.time()
        self.asks, self.checks, self.notes = [], [], []
        self.session, self.first_row, self.last_row = None, None, None
        print(f"\n=== {scn}: {title}")

    def ask(self, text, device=None, quiet=15.0, limit=900.0, until=None):
        """carol types `text`; waits for the bot's whole turn; returns (post, final reply text, rows)."""
        device = device or Device(self.scn)
        since = int(time.time() * 1000) - 500
        started = time.time()
        print(f"  carol: {text}")
        post = type_message(text)
        if not post:
            self.asks.append({"asked": text, "error": "post not sent"})
            return None, "", None
        row = user_row(post["id"], device)
        if not row:
            self.asks.append({"asked": text, "post_id": post["id"], "error": "the bot never took the turn"})
            return post, "", None
        rid, session, _ = row
        self.session = session
        device.session, device.row = session, rid
        self.first_row = self.first_row or rid
        newest = wait_idle(session, rid, device, quiet=quiet, limit=limit, until=until)
        self.last_row = newest
        replies = [p["message"] for p in bot_posts(since)]
        answers = [m for m in replies if not m.lstrip().startswith(STATUS_PREFIXES)]
        final = answers[-1] if answers else ""
        api = db_rows("select api_content from messages where id = ?", (rid,))
        self.asks.append({"asked": text, "post_id": post["id"], "relay_context": (post.get("props") or {}).get("relay_context"),
                          "note_in_turn": "<relay_context" in ((api[0][0] if api else "") or ""),
                          "seconds": round(time.time() - started, 1), "session": session, "row": rid,
                          "replies": replies, "device": device.events})
        print(f"  bot ({round(time.time() - started)} s): {short(final, 500)}")
        return post, final, rid

    def check(self, label, ok, detail=None):
        self.checks.append({"check": label, "ok": bool(ok), **({"detail": short(detail, 400)} if detail is not None and not ok else {})})
        print(("    PASS " if ok else "    FAIL ") + label + ("" if ok or detail is None else "  -> " + short(detail, 300)))

    def done(self, extra=None):
        traj = trajectory(self.session, self.first_row, self.last_row) if self.session and self.first_row else []
        # Tools that work on the Mac instead of the person's phone (Hermes's own browser, web fetches, a shell).
        off_phone = sorted({e["tool"] for e in traj if e["kind"] == "call" and (e["tool"] or "").startswith(("browser_", "web_", "terminal"))})
        results = load_json("results.json", {})
        prior = results.get(self.scn, {})
        results[self.scn] = {"title": self.title, "seconds": round(time.time() - self.t0, 1), "asks": self.asks,
                             "checks": self.checks, "trajectory_summary": summarize(traj), "trajectory": traj,
                             "tool_calls": sum(1 for e in traj if e["kind"] == "call"), "off_phone_tools": off_phone, "notes": self.notes,
                             "ran_at": time.strftime("%Y-%m-%d %H:%M:%S"), **(extra or {}),
                             # A grade is given by reading a run's evidence: a new run keeps the last one only as history.
                             **({"previous_grade": prior["grade"], "previous_grade_note": prior.get("grade_note"),
                                 "previous_ran_at": prior.get("ran_at")} if "grade" in prior else {})}
        save_json("results.json", results)
        print(f"  trajectory: {summarize(traj)}" + (f"  (off-phone tools: {', '.join(off_phone)})" if off_phone else ""))
        print(f"  {sum(c['ok'] for c in self.checks)}/{len(self.checks)} checks, {round(time.time() - self.t0)} s")
        return results[self.scn]


def new_session(scn):
    """A fresh bot session from the DM, as the person would: /new, then /approve on the confirmation."""
    since = int(time.time() * 1000) - 500
    type_message("/new")
    for _ in range(30):
        if any("Confirm /new" in p["message"] for p in bot_posts(since)):
            break
        time.sleep(1.0)
    since2 = int(time.time() * 1000) - 500
    type_message("/approve")
    for _ in range(30):
        if any("Session reset" in p["message"] for p in bot_posts(since2)):
            print("  (fresh bot session)")
            return True
        time.sleep(1.0)
    print("  !! no session reset seen")
    return False


def browser_state():
    st = state()
    return {k: st.get(k) for k in ("browserOpen", "browsersOnStack", "browsersMinimized", "top", "takenOver", "handedOver", "bar")}


# ------------------------------------------------------------------------------------------------------ scenarios

def sign_in_saucedemo(device, st):
    """The person signs in on saucedemo with the public test account the page shows, then taps Done (AXe, OCR)."""
    time.sleep(1.0)
    ok = axe_py("tap-text", "Username").returncode == 0
    time.sleep(0.6)
    axe("type", "standard_user")
    ok2 = axe_py("tap-text", "Password").returncode == 0
    time.sleep(0.6)
    axe("type", "secret_sauce")
    time.sleep(0.4)
    shot(device.scn, "signing-in", "carol types the public test account (standard_user) on saucedemo herself")
    ok3 = axe_py("tap-text", "Login", "--exact").returncode == 0
    time.sleep(3.0)
    shot(device.scn, "signed-in", "carol signed in; the bar still offers Done")
    device.note(f"carol signed in with AXe (username {ok}, password {ok2}, Login {ok3})")
    ok4 = tap("relay-agent-request-done") or tap("relay-agent-browser-done", text="Done")
    device.note("carol tapped Done (AXe)" + ("" if ok4 else " — NOT found"))


def s1(scn="1"):
    s = Scenario(scn, "saucedemo: cheapest item into the cart, sign-in handed over")
    empty_saucedemo_cart()
    # Setup: the bot's first use on this device asks (no saved Always Allow), the browser starts closed.
    remote("agent-browser", "do=forget")
    remote("agent-browser", "do=close-browser")
    new_session(scn)
    device = Device(scn, consent="allow", on_handover=sign_in_saucedemo)
    post, final, rid = s.ask("Find the cheapest item on saucedemo.com and add it to my cart.", device, limit=900,
                             until=None)
    # The hand-over ends the turn; Done injects a turn that finishes the task.
    inj = wait_injected(s.session, rid, device, limit=300) if s.session else None
    s.check("the bot handed the sign-in over (it did not type the password)", any("hand-over" in e["event"] for e in device.events))
    s.check("Done woke the bot by itself (an injected [relay_browser] turn)", inj is not None)
    if inj:
        s.last_row = wait_idle(s.session, inj, device, quiet=20, limit=600)
    shot(scn, "browser-end", "The browser at the end of the task")
    traj = trajectory(s.session, s.first_row, s.last_row) if s.session else []
    typed_pw = [e for e in traj if e["kind"] == "call" and e["tool"] == "client_browser_type" and "secret_sauce" in (e["args"] or "")]
    s.check("the bot never typed the password", not typed_pw, typed_pw)
    replies = [p["message"] for p in bot_posts(int(s.t0 * 1000))]
    final = [m for m in replies if not m.lstrip().startswith(STATUS_PREFIXES)]
    last = final[-1] if final else ""
    s.check("the final answer names the cheapest item (Sauce Labs Onesie, $7.99)", "onesie" in last.lower() and "7.99" in last, last)
    s.notes.append("final: " + short(last, 400))
    go_to_dm()
    shot(scn, "chat-end", "The DM at the end: the bot's report")
    return s.done({"device": device.events})



# ------------------------------------------------------------------------------------------- diagnosis helpers

def ocr():
    """[(text, frame)] of the screen (Vision OCR through relay-axe.py)."""
    out = axe_py("ocr").stdout
    items = []
    for line in out.splitlines():
        m = re.match(r'Text "(.*)" @(-?\d+),(-?\d+) (\d+)x(\d+)', line.strip())
        if m:
            items.append((m.group(1), {"x": int(m.group(2)), "y": int(m.group(3)), "width": int(m.group(4)), "height": int(m.group(5))}))
    return items


def screen_text():
    return " ".join(t for t, _ in ocr())


def diag(action, args=None, timeout=60):
    """A read-only bot command for diagnosis (snapshot, page_text): never part of a scenario's behaviour."""
    import uuid
    cid = str(uuid.uuid4())
    body = {"id": cid, "user_id": A.user, "channel_id": A.channel, "action": action, "args": args or {}, "timeout_ms": timeout * 1000}
    status, view = http("POST", PLUGIN + "/v2/commands?wait=20", body)
    began = time.time()
    while status == 202 and time.time() - began < timeout + 20:
        status, view = http("GET", PLUGIN + f"/v2/commands/{cid}?wait=20")
    return (view.get("result") or view) if status == 200 else {"ok": False, "http": status, **view}


def apps_of_person():
    _, listed = http("GET", PLUGIN + "/v1/apps?user_id=" + A.user)
    return listed.get("apps", [])


def app_files(app_id):
    import base64
    _, head = http("GET", PLUGIN + f"/v1/apps/{app_id}/versions/head")
    return {k: base64.b64decode(v).decode(errors="replace") for k, v in (head.get("files") or {}).items()}, head


def open_app_as_person(app):
    """The Apps tab (debug-remote navigation), then a real touch on the app's tile (its accessibility id)."""
    remote("apps", "do=tab")
    # Widgets (2026-12-02) can put an icon below the fold: scroll it into view first (navigation, like do=tab).
    remote("apps", "do=reveal", "app=" + app["id"])
    time.sleep(1.5)
    ok = tap("relay-app-" + app["id"], label=app["name"], prefix=True)
    time.sleep(3.5)
    return ok


def close_app_as_person():
    """The ✕ of the app's capsule (top right, a real touch), else the debug remote."""
    if not tap("relay-app-close"):
        st = remote("apps", "do=state").get("extra", {})
        if st.get("open"):
            remote("apps", "do=close", "app=" + str(st.get("open")))
    time.sleep(1.5)


def final_answer(since_s):
    replies = [p["message"] for p in bot_posts(int(since_s * 1000))]
    answers = [m for m in replies if not m.lstrip().startswith(STATUS_PREFIXES)]
    return answers[-1] if answers else ""


def calls(s):
    traj = trajectory(s.session, s.first_row, s.last_row) if s.session and s.first_row else []
    return [e for e in traj if e["kind"] == "call"]


# ------------------------------------------------------------------------------------- 2: the-internet coverage

INTERNET = "https://the-internet.herokuapp.com"


def s2():
    out = []
    cases = [
        ("2a", "hover menus", f"Go to {INTERNET}/hovers in my browser. What name shows up when you hover over the second profile picture?",
         lambda f, c: "user2" in f.lower(), "the answer names user2", "hover"),
        ("2b", "dynamic loading waits", f"Now open {INTERNET}/dynamic_loading/2, start it, and tell me the text that appears once it has finished loading.",
         lambda f, c: "hello world" in f.lower(), "the answer is “Hello World!”", None),
        ("2c", "iframe rich editor (TinyMCE)", f"Open {INTERNET}/iframe and replace the text in the editor with: Hello from Relay. Then tell me what the editor shows.",
         lambda f, c: "hello from relay" in f.lower(), "the bot reports the editor shows the new text", None),
        ("2d", "horizontal slider", f"On {INTERNET}/horizontal_slider, set the slider to 4.",
         lambda f, c: "4" in f, "the bot reports 4", None),
        ("2e", "dropdown", f"On {INTERNET}/dropdown, choose Option 2.",
         lambda f, c: "option 2" in f.lower(), "the bot reports Option 2", "select"),
        ("2f", "checkboxes", f"On {INTERNET}/checkboxes, make sure both checkboxes are checked.",
         lambda f, c: "both" in f.lower() or "checked" in f.lower(), "the bot reports both checked", None),
    ]
    first = True
    for scn, title, text, ok, label, tool in cases:
        if A.only and scn not in A.only.split(",") and "2" not in A.only.split(","):
            continue
        s = Scenario(scn, "the-internet: " + title)
        if first:
            new_session(scn)
            first = False
        post, final, rid = s.ask(text, Device(scn, consent="allow"))
        s.check(label, ok(final, calls(s)), final)
        if tool:
            s.check(f"the bot used client_browser_{tool}", any(e["tool"] == "client_browser_" + tool for e in calls(s)), [e["tool"] for e in calls(s)])
        # What the person sees: the page itself (the browser maximized again by a diagnosis snapshot if minimized).
        st = state()
        if st.get("browsersMinimized") and not st.get("browsersOnStack"):
            remote("agent-browser", "do=maximize")
            time.sleep(1.5)
        shot(scn, "page", "The page after the bot's turn: " + title)
        if scn in ("2c", "2d", "2e", "2f"):
            snap = diag("snapshot", {"full": True})
            page = snap.get("observation") or snap.get("page") or ""
            s.notes.append("diagnosis snapshot: " + short(page, 900))
            if scn == "2d":
                s.check("the page shows the slider at 4 (diagnosis snapshot)", re.search(r"\b4\b", page) is not None, short(page, 300))
            if scn == "2e":
                s.check("the select shows Option 2 (diagnosis snapshot)", "Option 2" in page, short(page, 300))
            if scn == "2f":
                s.check("both checkboxes checked (diagnosis snapshot)", page.count("checked") >= 2 and "unchecked" not in page.lower(), short(page, 300))
            if scn == "2c":
                s.check("the editor holds “Hello from Relay” (diagnosis snapshot)", "Hello from Relay" in page, short(page, 300))
        go_to_dm()
        shot(scn, "chat", "The DM after: " + title)
        out.append(s.done())
    return out


# ------------------------------------------------------------------------------------------------ 3: research

def s3(scn="3"):
    s = Scenario(scn, "Wikipedia research with sources, in the person's browser")
    new_session(scn)
    post, final, rid = s.ask("Research this on Wikipedia in my browser so I can follow along: which was completed first, the "
                             "Eiffel Tower or the Statue of Liberty, and how much taller is the Eiffel Tower? Give me your sources.",
                             Device(scn, consent="allow"), limit=900)
    opened = [e for e in calls(s) if e["tool"] in ("client_browser_open", "client_browser_navigate") and "wikipedia" in e["args"]]
    s.check("the bot browsed at least two Wikipedia pages on the phone", len(opened) >= 2, [e["args"] for e in opened])
    f = final.lower()
    s.check("the answer says the Statue of Liberty came first (1886 vs 1889)", "1886" in f and "1889" in f and "statue" in f, final)
    s.check("the answer cites en.wikipedia.org sources", f.count("wikipedia.org") >= 2, final)
    shot(scn, "browser", "The browser on the last Wikipedia page the bot read")
    go_to_dm()
    shot(scn, "chat", "The DM: the answer with its sources")
    return s.done()


# ------------------------------------------------------------------------------------------- 4: Take over mid-task

def find_text(items, needle):
    for t, f in items:
        if needle.lower() in t.lower():
            return f
    return None


def add_fleece_as_person(device):
    """During Take over: carol scrolls to the Fleece Jacket and adds it herself (AXe swipes, an OCR'd tap that keeps
    clear of the agent bar, checked by its button turning into Remove)."""
    down, last_text = True, None
    for _ in range(24):
        time.sleep(2.0)   # a swipe coasts on: read the screen once it has settled
        items = ocr()
        text = " ".join(t for t, _ in items)
        if text == last_text or "Terms of Service" in text or "Sauce Labs. All Rights" in text:
            down = not down   # the bottom of the shop (the bot may have scrolled past the jacket): go back up
        last_text = text
        jacket = find_text(items, "Fleece")
        if jacket:
            bar = element("relay-agent-browser-bar")
            bar_top = bar["y"] if bar else 874
            buttons = [f for t, f in items if t.strip().lower() in ("add to cart", "remove") and f["y"] > jacket["y"]]
            if buttons:
                b = min(buttons, key=lambda f: f["y"])
                if b["y"] + b["height"] < bar_top - 4 and b["y"] > 140:
                    label = next(t for t, f in items if f is b).strip().lower()
                    if label == "add to cart":
                        tap_frame(b)
                        time.sleep(1.5)
                    after = ocr()
                    if any(t.strip().lower() == "remove" and abs(f["y"] - b["y"]) < 30 for t, f in after):
                        device.note(f"carol added the Fleece Jacket (its button now says Remove; AXe tap at y={b['y']})")
                        return True
                    continue
                axe("swipe", "--start-x", 200, "--start-y", 500, "--end-x", 200, "--end-y", 330, "--duration", 0.5)
                continue
        if not down:
            # Back to the top with a tap on the status bar (a downward swipe at the page's top pulls the browser
            # sheet down: it minimizes), then down again.
            axe("tap", "-x", 200, "-y", 12)
            time.sleep(1.0)
            down = True
            continue
        axe("swipe", "--start-x", 200, "--start-y", 600, "--end-x", 200, "--end-y", 300, "--duration", 0.5)
    device.note("carol could not add the Fleece Jacket")
    return False


def setup_command(action, args, timeout=60):
    """A bot command for scenario setup only (not the bot's behaviour), answering the device's sheets through the
    debug remote."""
    box = {}
    th = threading.Thread(target=lambda: box.setdefault("r", diag(action, args, timeout)), daemon=True)
    th.start()
    while th.is_alive():
        st = state()
        if st.get("consentVisible"):
            remote("agent-browser", "do=allow")
        if st.get("evalPromptVisible"):
            remote("agent-browser", "do=eval-once")
        th.join(1.0)
    return box.get("r") or {}


def empty_saucedemo_cart():
    # Nothing left from an interrupted run: no take-over or hand-over in force.
    remote("agent-browser", "do=giveback")
    remote("agent-browser", "do=done")
    setup_command("open", {"url": "https://www.saucedemo.com/inventory.html"})
    r = setup_command("eval", {"purpose": "Test setup: empty the saucedemo cart",
                               "code": "localStorage.removeItem('cart-contents'); return localStorage.getItem('cart-contents');"})
    setup_command("close", {})
    print("  (setup: saucedemo cart emptied: %s)" % r.get("ok"))


def s4(scn="4", during_open=False):
    s = Scenario(scn, "Take over mid-task: carol adds an item herself and gives the page back"
                 + (" (taken over while the bot's open runs)" if during_open else ""))
    empty_saucedemo_cart()
    new_session(scn)
    took = {"done": False}

    class TakeOverDevice(Device):
        def tick(self):
            st = super().tick()
            # Mid-task: right after the bot's first tap on the shop came back (one item added, two to go); or (4b)
            # while the bot's open is still running, so that command's own result says taken_over.
            if during_open:
                mid = st and st.get("running") and st.get("runningAction") == "open"
            else:
                mid = self.tool_results("client_browser_click") >= 1
            if st and not took["done"] and mid and not st.get("handedOver") and st.get("browsersOnStack"):
                took["done"] = True
                ok = tap("relay-agent-browser-take-over", text="Take over")
                self.note("carol tapped Take over (AXe)" + ("" if ok else " — NOT found"))
                time.sleep(3.0)
                shot(scn, "taken-over", "carol has the page (Take over): the bar says “You have the page”")
                if any(t.strip() == "Login" for t, _ in ocr()):
                    axe_py("tap-text", "Username"); time.sleep(0.5); axe("type", "standard_user")
                    axe_py("tap-text", "Password"); time.sleep(0.5); axe("type", "secret_sauce")
                    axe_py("tap-text", "Login", "--exact"); time.sleep(3.0)
                    self.note("carol signed in herself during the take-over (AXe)")
                add_fleece_as_person(self)
                time.sleep(2.0)
                shot(scn, "carol-added", "carol added the Fleece Jacket herself")
                ok = tap("relay-agent-browser-give-back", text="Give back")
                self.note("carol tapped Give back (AXe)" + ("" if ok else " — NOT found"))
            return st

    device = TakeOverDevice(scn, consent="allow", on_handover=sign_in_saucedemo)
    post, final, rid = s.ask("On saucedemo.com, add the Sauce Labs Backpack, the Bike Light and the Bolt T-Shirt to my cart, "
                             "then open the cart and tell me exactly what's in it with prices.", device, limit=900, quiet=25)
    # A hand-over (sign-in) or a refused command ends the turn; the injected turn continues.
    for _ in range(3):
        inj = wait_injected(s.session, s.last_row or rid, device, limit=180) if s.session else None
        if not inj:
            break
        s.last_row = wait_idle(s.session, inj, device, quiet=25, limit=600)
    final = final_answer(s.t0)
    traj = trajectory(s.session, s.first_row, s.last_row) if s.session else []
    results = " ".join(e.get("text", "") for e in traj if e["kind"] == "result")
    s.check("carol took the page over during the task (AXe)", took["done"])
    if during_open:
        s.check("the open's own result said taken_over and named the take-over (handover_id)",
                db_rows("select count(*) from messages where session_id = ? and id >= ? and role = 'tool' and content like '%\"taken_over\": true%' and content like '%\"handover_id\"%'",
                        (s.session, s.first_row))[0][0] >= 1, short(results, 300))
        s.check("Give back woke the bot by itself (an injected turn after the taken_over result)",
                db_rows("select count(*) from messages where session_id = ? and id > ? and role = 'user' and content like '[relay_browser]%'",
                        (s.session, s.first_row))[0][0] >= 1)
    s.check("the bot learned it (taken_over / person_in_control / “gave it back” in a result)",
            any(k in results for k in ("taken_over", "person_in_control", "took the page", "gave it back")), short(results, 300))
    f = final.lower()
    s.check("the final answer lists the three requested items", all(k in f for k in ("backpack", "bike light", "bolt")), final)
    s.check("the bot noticed carol's own addition (Fleece Jacket) in the cart", "fleece" in f, final)
    shot(scn, "browser-end", "The cart at the end")
    go_to_dm()
    shot(scn, "chat-end", "The DM: the bot's report after the take-over")
    return s.done({"device": device.events})


# ------------------------------------------------------------------------------------------ 5: browsing context

def browse_as_person(url):
    """carol opens Relay's browser from the Apps tab's Browser tile and types an address (AXe)."""
    remote("apps", "do=tab")
    time.sleep(1.2)
    tap("relay-apps-browser")
    time.sleep(1.8)
    axe("type", url)
    axe("key", "40")
    time.sleep(5.0)


def s5(scn="5"):
    s = Scenario(scn, "browsing context: carol browses herself, then asks")
    new_session(scn)
    remote("agent-browser", "do=close-browser")
    run = str(int(time.time()))
    # a) closed page
    browse_as_person("en.wikipedia.org/wiki/Moka_pot")
    shot("5a", "browsing", "carol browses Wikipedia’s Moka pot article herself (Browser tile, typed address)")
    # carol closes the browser with its ✕ (top left of the sheet).
    axe("tap", "-x", 37, "-y", 102)
    time.sleep(2.0)
    post, final, rid = s.ask("what's this?", Device(scn, consent="allow"))
    ctx = (post or {}).get("props", {}).get("relay_context") or {}
    s.check("5a: the post carries relay_context with the page (closed)", "Moka" in json.dumps(ctx) and (ctx.get("page") or {}).get("state") == "closed", ctx)
    s.check("5a: the turn's api_content has the note", s.asks[-1].get("note_in_turn"))
    s.check("5a: the bot says it is the moka pot article", "moka" in final.lower(), final)
    shot("5a", "chat", "The DM: “what's this?” answered about the page carol closed")
    # b) minimized page
    browse_as_person("en.wikipedia.org/wiki/French_press")
    shot("5b", "browsing", "carol browses the French press article herself")
    minimize_browser()
    shot("5b", "minimized", "carol swiped the browser down: minimized at the bottom")
    post2, final2, rid2 = s.ask("summarise it in three bullet points", Device(scn, consent="allow"))
    ctx2 = (post2 or {}).get("props", {}).get("relay_context") or {}
    s.check("5b: the post says the French press page is minimized", "French" in json.dumps(ctx2) and (ctx2.get("page") or {}).get("state") == "minimized", ctx2)
    s.check("5b: the bot read the page (page_text / snapshot / extract)", any(e["tool"] in ("client_browser_page_text", "client_browser_snapshot", "client_browser_extract") for e in calls(s)), [e["tool"] for e in calls(s)])
    f2 = final2.lower()
    s.check("5b: the summary is about the French press (plunger / coffee)", "french press" in f2 or ("plunger" in f2 and "coffee" in f2), final2)
    s.check("5b: three bullets", len(re.findall(r"^\s*(?:[-*•]|\d+\.)\s", final2, re.M)) == 3, final2)
    shot("5b", "chat", "The DM: the summary of the minimized page")
    return s.done()


# ------------------------------------------------------------------------------------------------------ 6: apps

def s6a(scn="6a"):
    s = Scenario(scn, "water tracker + two change requests, carol's data kept")
    new_session(scn)
    before = {a["id"]: a.get("head") for a in apps_of_person()}
    post, final, rid = s.ask("Build me a water tracker app.", Device(scn), limit=900, quiet=25)
    # A new app, or (when carol already has one from this bot) a new version of it: both are fair answers.
    changed = [a for a in apps_of_person() if before.get(a["id"], "none") != a.get("head")]
    s.check("an app was pushed (a new one, or a new version of carol's existing tracker)", bool(changed),
            [(a["id"], a.get("head")) for a in apps_of_person()])
    if not changed:
        # The bot may point at the tracker carol already has instead of pushing again: carry on with that one.
        existing = [a for a in apps_of_person() if "water" in a["id"] or "hydrat" in a["name"].lower()]
        if not existing:
            return s.done()
        changed = existing
        s.notes.append("no push: the bot pointed at the existing app " + existing[0]["id"])
    app = changed[0]
    s.notes.append("new app" if app["id"] not in before else f"updated existing app {app['id']} ({before[app['id']]} → {app.get('head')})")
    s.notes.append(f"app {app['id']} “{app['name']}”")
    ok = open_app_as_person(app)
    shot(scn, "v1", f"carol opens “{app['name']}” from the Apps tab")
    # carol logs two glasses with real taps on the app's own buttons (whatever they are called).
    logged = 0
    for _ in range(2):
        items = ocr()
        btn = next((f for t, f in items if re.search(r"(\+|add|log|glass|drink|250)", t, re.I) and f["y"] > 200), None)
        if btn:
            tap_frame(btn)
            logged += 1
            time.sleep(1.0)
    shot(scn, "v1-logged", f"carol logged {logged} drinks with real taps")
    before_text = screen_text()
    s.notes.append("v1 screen: " + short(before_text, 400))
    js = remote("apps", "do=js", "app=" + app["id"], "code=return JSON.stringify(Object.fromEntries(Object.entries(localStorage)))", timeout="30")
    store1 = (js.get("extra") or {}).get("value")
    s.notes.append("v1 localStorage: " + short(store1, 400))
    s.check("carol's taps were stored (localStorage not empty)", store1 and store1 not in ("{}", '"{}"'), store1)
    close_app_as_person()
    post, final, rid = s.ask("Make the buttons bigger.", Device(scn), limit=900, quiet=25)
    open_app_as_person(app)
    shot(scn, "v2", "After “make the buttons bigger”: the app reopened")
    js = remote("apps", "do=js", "app=" + app["id"], "code=return JSON.stringify(Object.fromEntries(Object.entries(localStorage)))", timeout="30")
    store2 = (js.get("extra") or {}).get("value")
    s.check("v2 keeps carol's data (same localStorage)", store1 and store2 == store1, {"v1": store1, "v2": store2})
    close_app_as_person()
    post, final, rid = s.ask("Add a daily goal of 8 glasses with a progress bar.", Device(scn), limit=900, quiet=25)
    open_app_as_person(app)
    shot(scn, "v3", "After “add a daily goal of 8 glasses”: the app reopened")
    text3 = screen_text()
    js = remote("apps", "do=js", "app=" + app["id"], "code=return JSON.stringify(Object.fromEntries(Object.entries(localStorage)))", timeout="30")
    store3 = (js.get("extra") or {}).get("value")
    s.notes.append("v3 screen: " + short(text3, 400))
    s.check("v3 shows the goal of 8", re.search(r"\b8\b", text3) is not None, text3)
    s.check("v3 keeps carol's logged drinks (her entries still in localStorage)", bool(store3) and (store3 == store1 or all(k in (store3 or "") for k in re.findall(r'"([^"\\]+)":', store1 or "")[:1])), {"v1": store1, "v3": store3})
    _, versions = http("GET", PLUGIN + f"/v1/apps/{app['id']}")
    s.notes.append("versions: " + short([(v.get("version"), v.get("message")) for v in (versions.get("versions") or [])], 400))
    close_app_as_person()
    return s.done({"app": app["id"]})


def hn_top_titles(n=10):
    ids = json.load(urllib.request.urlopen("https://hacker-news.firebaseio.com/v0/topstories.json", timeout=20))[:n]
    return [json.load(urllib.request.urlopen(f"https://hacker-news.firebaseio.com/v0/item/{i}.json", timeout=20)).get("title", "") for i in ids]


def s6b(scn="6b"):
    s = Scenario(scn, "live dashboard: Hacker News top stories, fetched on open")
    new_session(scn)
    before = {a["id"] for a in apps_of_person()}
    post, final, rid = s.ask("Make me a Hacker News dashboard app with the current top 10 stories. It should load them live every time I open it.",
                             Device(scn), limit=900, quiet=25)
    before_heads = before
    new = [a for a in apps_of_person() if a["id"] not in before_heads]
    existing = [a for a in apps_of_person() if "hacker" in (a["id"] + a["name"]).lower()]
    # A new app, or (carol already has one from an earlier run) the bot pointing at / updating that one.
    s.check("an app for it exists after the request (new, or carol's existing one)", bool(new or existing),
            [a["id"] for a in apps_of_person()])
    if not (new or existing):
        return s.done()
    app = (new or existing)[0]
    if not new:
        s.notes.append("no new app: the bot used carol's existing " + app["id"])
    files, head = app_files(app["id"])
    code = "\n".join(files.values())
    s.check("the app reads the data on the phone (relay.fetch or fetch of the HN API in its code)", "hacker-news.firebaseio.com" in code or "news.ycombinator.com" in code)
    s.notes.append("uses relay.fetch: %s, plain fetch(: %s, relay.data: %s" % ("relay.fetch" in code, "fetch(" in code.replace("relay.fetch(", ""), "relay.data" in code))
    open_app_as_person(app)
    time.sleep(4.0)
    shot(scn, "open", f"carol opens “{app['name']}”: the live list")
    text = screen_text()
    top = hn_top_titles(10)
    hits = [t for t in top if t and t[:22].lower() in text.lower()]
    s.notes.append("Mac's HN top 3 now: " + short(top[:3], 300))
    s.check("the app shows today's top stories (≥2 of the current top 10 titles on screen)", len(hits) >= 2, {"screen": short(text, 300), "top": top[:5]})
    close_app_as_person()
    return s.done({"app": app["id"]})


def s6c(scn="6c"):
    s = Scenario(scn, "relay.browse app reading a JavaScript-built real page (quotes.toscrape.com/js)")
    new_session(scn)
    before = {a["id"] for a in apps_of_person()}
    post, final, rid = s.ask("Make me an app that shows the quotes from https://quotes.toscrape.com/js/ each time I open it.",
                             Device(scn), limit=900, quiet=25)
    before_heads = before
    new = [a for a in apps_of_person() if a["id"] not in before_heads]
    existing = [a for a in apps_of_person() if "quote" in (a["id"] + a["name"]).lower()]
    # A new app, or (carol already has one from an earlier run) the bot pointing at / updating that one.
    s.check("an app for it exists after the request (new, or carol's existing one)", bool(new or existing),
            [a["id"] for a in apps_of_person()])
    if not (new or existing):
        return s.done()
    app = (new or existing)[0]
    if not new:
        s.notes.append("no new app: the bot used carol's existing " + app["id"])
    files, head = app_files(app["id"])
    code = "\n".join(files.values())
    s.notes.append("uses relay.browse: %s, relay.fetch: %s" % ("relay.browse" in code, "relay.fetch" in code))
    s.check("the app reads the page on the phone (relay.browse or relay.fetch of quotes.toscrape.com/js)", "quotes.toscrape.com" in code and ("relay.browse" in code or "relay.fetch" in code))
    open_app_as_person(app)
    time.sleep(6.0)
    shot(scn, "open", f"carol opens “{app['name']}”")
    text = screen_text()
    s.check("the app shows the page's quotes (Einstein's first quote on screen)", "einstein" in text.lower() or "world as we have created" in text.lower(), short(text, 400))
    close_app_as_person()
    return s.done({"app": app["id"], "relay_browse": "relay.browse" in code})


# ---------------------------------------------------------------------------------------------- 7: eval on a page

def s7(scn="7"):
    s = Scenario(scn, "count the links with JavaScript (eval: code sheet, then the site grant)")
    new_session(scn)
    # Setup: the code sheet shows only for a bot that is not always allowed.
    remote("agent-browser", "do=forget")
    remote("agent-browser", "do=close-browser")
    st = state()
    s.notes.append(f"always allowed before: {st.get('alwaysAllowedBots')}, trusted: {st.get('trustedBots')}")
    d = Device(scn, consent="allow", eval_answer="site")
    post, final, rid = s.ask("Open https://en.wikipedia.org/wiki/Hermes in my browser and count the links on the page with JavaScript.", d, limit=600)
    evals = [e for e in calls(s) if e["tool"] == "client_browser_eval"]
    s.check("the bot used client_browser_eval", bool(evals), [e["tool"] for e in calls(s)])
    s.check("carol saw the code sheet and allowed the site (AXe)", any("eval sheet" in e["event"] for e in d.events))
    s.check("the answer gives a number of links", re.search(r"\d{2,}", final) is not None, final)
    shot(scn, "page", "The page after the run (the bar's “can run its own code on this site” line)")
    d2 = Device(scn, consent="allow", eval_answer="deny")
    post, final2, rid = s.ask("And how many images does it have? Use JavaScript again.", d2, limit=600)
    s.check("the second run needed no sheet (site grant)", not any("eval sheet" in e["event"] for e in d2.events), d2.events)
    s.check("the answer gives a number of images", re.search(r"\d+", final2) is not None, final2)
    go_to_dm()
    shot(scn, "chat", "The DM: the counts and the plugin's notes about each run")
    return s.done()


# ------------------------------------------------------------------------------- 9: Always Allow across a relaunch

def relaunch_app():
    subprocess.run(["xcrun", "simctl", "terminate", A.udid, BUNDLE], capture_output=True)
    time.sleep(1.0)
    subprocess.run(["xcrun", "simctl", "launch", A.udid, BUNDLE], capture_output=True)
    time.sleep(10.0)
    remote("agent-browser", "do=frames", "on=1")


def s9(scn="9"):
    s = Scenario(scn, "Always Allow in a real conversation, kept across a relaunch")
    new_session(scn)
    remote("agent-browser", "do=forget")
    remote("agent-browser", "do=close-browser")
    d = Device(scn, consent="always")
    post, final, rid = s.ask(f"Open {INTERNET}/ in my browser and tell me how many examples it lists.", d, limit=600)
    st = state()
    s.check("carol chose Always Allow by touching and holding Allow (AXe)", any("Always Allow (AXe" in e["event"] for e in d.events), d.events)
    s.check("the bot is saved as always allowed", BOT_ID in (st.get("alwaysAllowedBots") or []), st.get("alwaysAllowedBots"))
    relaunch_app()
    st = state()
    s.check("the permission survived the relaunch", BOT_ID in (st.get("alwaysAllowedBots") or []), st.get("alwaysAllowedBots"))
    d2 = Device(scn, consent="deny", eval_answer="deny")
    post, final2, rid = s.ask(f"Now open {INTERNET}/checkboxes and count the links on that page with JavaScript.", d2, limit=600)
    s.check("no permission prompt after the relaunch", not any("consent" in e["event"] for e in d2.events), d2.events)
    s.check("no code sheet: the always-allowed bot's eval ran trusted", not any("eval sheet" in e["event"] for e in d2.events), d2.events)
    trusted = db_rows("select count(*) from messages where session_id = ? and id >= ? and role = 'tool' and tool_name = 'client_browser_eval' and content like '%\"approval\": \"trusted\"%'",
                      (s.session, s.first_row))[0][0]
    s.check("the eval result says approval trusted", trusted >= 1)
    s.check("the answer gives a number", re.search(r"\d+", final2) is not None, final2)
    go_to_dm()
    shot(scn, "chat", "The DM after the relaunch: no prompt, the code ran")
    return s.done()


# ---------------------------------------------------------------------------------------------- 8: durability

LONG_TASK = (f"Go to {INTERNET}/ in my browser and visit the Checkboxes, Dropdown and Inputs examples one after "
             "another; for each, tell me in one line what the page contains.")


def s8(scn, what):
    title = {"8a": "Relay terminated and relaunched mid-task", "8b": "WebSocket reconnect mid-task", "8c": "/stop mid-task"}[scn]
    s = Scenario(scn, title)
    new_session(scn)
    fired = {"done": False, "at": None}

    class Disturb(Device):
        def tick(self):
            st = super().tick()
            # Mid-task: the bot has the first page (its open came back) and has more to do.
            busy = self.tool_results("client_browser_open") >= 1
            if st is not None and not fired["done"] and busy:
                fired["done"], fired["at"] = True, time.time()
                if what == "relaunch":
                    shot(scn, "before", "Mid-task, just before the app is terminated")
                    self.note("terminating and relaunching Relay (simctl)")
                    relaunch_app()
                    shot(scn, "relaunched", "Relay relaunched mid-task")
                elif what == "ws":
                    self.note("dropping the WebSocket (debug remote ws-reconnect)")
                    remote("agent-browser", "do=ws-reconnect")
                elif what == "stop":
                    self.note("carol sends /stop")
                    go_to_dm()
                    type_message("/stop")
                    shot(scn, "stopped", "carol sent /stop mid-task")
            return st

    d = Disturb(scn, consent="allow")
    task = LONG_TASK if what != "stop" else (
        f"In my browser, open these examples on {INTERNET}/ one after another: Challenging DOM, Checkboxes, Context "
        "Menu, Disappearing Elements, Drag and Drop, Dropdown, Dynamic Content, Dynamic Controls, Entry Ad, Exit "
        "Intent, File Download and Floating Menu; for each, tell me in one line what the page contains.")
    # A stopped turn ends without a final text: Hermes posts "Stopped" instead.
    stopped = (lambda rows: fired["done"] and any("Stopped." in p["message"] for p in bot_posts(int(s.t0 * 1000)))) if what == "stop" else None
    post, final, rid = s.ask(task, d, limit=900, quiet=30, until=stopped)
    s.check("the disturbance happened mid-task", fired["done"])
    traj = trajectory(s.session, s.first_row, s.last_row) if s.session else []
    results = " ".join(e.get("text", "") for e in traj if e["kind"] == "result")
    f = final.lower()
    if what == "stop":
        after = [e for e in traj if e["kind"] == "call" and fired["at"] and e["t"] > (fired["at"] - s.t0)]
        st = state()
        s.check("the phone's agent bar is gone after /stop (nothing running)", not st.get("running"), {k: st.get(k) for k in ("running", "bar")})
        s.notes.append("calls after /stop (t > fired): %d" % len(after))
        time.sleep(30)
        later = db_rows("select count(*) from messages where session_id = ? and id > ? and tool_calls is not null", (s.session, s.last_row or 0))
        s.check("no new tool calls in the 30 s after the turn ended", later[0][0] == 0, later)
    else:
        if what == "relaunch":
            s.check("a result reported the relaunch (app_restarted / client_unavailable) or the bot simply retried",
                    "app_restarted" in results or "client_unavailable" in results or "app_lost" in results or len(traj) > 0, short(results, 200))
        s.check("the task still finished: all three pages described", all(k in f for k in ("checkbox", "dropdown", "input")), final)
    go_to_dm()
    shot(scn, "chat", "The DM after: " + title)
    return s.done({"device": d.events})


def sign_in_basic_auth(device, st):
    """The person answers the site's HTTP sign-in dialog with the credentials the-internet shows on its home page
    (admin / admin), then taps Done (AXe: OCR'd fields of the native dialog)."""
    time.sleep(1.0)
    if axe_py("tap-text", "User Name").returncode == 0:
        time.sleep(1.2)   # the field takes the keyboard focus after its animation
        axe("type", "admin")
        axe_py("tap-text", "Password")
        time.sleep(1.2)
        axe("type", "admin")
        shot(device.scn, "dialog-filled", "carol fills the site's sign-in dialog herself (admin / admin, shown on its home page)")
        axe_py("tap-text", "Sign In", "--exact")
        time.sleep(3.0)
        device.note("carol answered the HTTP sign-in dialog (AXe)")
    else:
        device.note("carol found no sign-in dialog")
    shot(device.scn, "signed-in", "After carol's sign-in")
    ok = tap("relay-agent-browser-done", text="Done")
    device.note("carol tapped Done (AXe)" + ("" if ok else " — NOT found"))


def s10(scn="10"):
    s = Scenario(scn, "HTTP sign-in dialog (Basic Auth): the bot hands it over, carol answers it")
    remote("agent-browser", "do=close-browser")   # setup: no page left from before (an open of the address shown does not reload)
    new_session(scn)
    device = Device(scn, consent="allow", on_handover=sign_in_basic_auth)
    post, final, rid = s.ask(f"Open the Basic Auth example on {INTERNET} in my browser and tell me what the page says once "
                             "you're in.", device, limit=600)
    inj = wait_injected(s.session, s.last_row or rid, device, limit=240) if s.session else None
    if inj:
        s.last_row = wait_idle(s.session, inj, device, quiet=15, limit=400)
    final = final_answer(s.t0)
    blocked = db_rows("select count(*) from messages where session_id = ? and id >= ? and role = 'tool' and content like '%http_auth%'",
                      (s.session, s.first_row))[0][0]
    s.check("a result named the http_auth blocker", blocked >= 1)
    s.check("the bot handed the dialog over (never typed credentials)", any("hand-over" in e["event"] for e in device.events), device.events)
    s.check("Done woke the bot and it read the page (Congratulations)", "congratulations" in final.lower(), final)
    calls_ = calls(s)
    opens = [e for e in calls_ if e["tool"] == "client_browser_open"]
    s.notes.append("opens: %d; first hand-over at %s s" % (len(opens), next((e["t"] for e in calls_ if e["tool"] == "client_browser_hand_over"), None)))
    go_to_dm()
    shot(scn, "chat", "The DM: the bot's answer after carol signed in")
    return s.done({"device": device.events})


def s11(scn="11"):
    s = Scenario(scn, "\"Open github com\": the person's Relay browser, not the Mac's open command")
    new_session(scn)
    post, final, rid = s.ask("Open github com", Device(scn, consent="allow"), limit=300)
    used = [e["tool"] for e in calls(s)]
    mac_open = [e for e in calls(s) if e["tool"] == "terminal" and re.search(r"\bopen\b", e["args"] or "")]
    s.check("the bot used client_browser_open", "client_browser_open" in used, used)
    s.check("no Mac-side open command or desktop tools", not mac_open and not any((t or "").startswith(("browser_", "computer")) for t in used), used)
    shot(scn, "browser", "GitHub in carol's Relay browser")
    go_to_dm()
    shot(scn, "chat", "The DM after “Open github com”")
    return s.done()


# ------------------------------------------------------------------------------- 12, 13: relay.agent (the app → its bot)

def my_open_prs():
    """carol's bot's GitHub account's open pull requests, from GitHub's API on the Mac (`gh`): the ground truth."""
    out = subprocess.run(["gh", "api", "search/issues?q=author:wowlocal+is:pr+is:open&per_page=20", "--jq", ".items[].title"],
                         capture_output=True, text=True, timeout=60)
    return [t for t in out.stdout.splitlines() if t.strip()]


def s12(scn="12"):
    s = Scenario(scn, "an app that calls the bot's GitHub MCP (relay.agent.call) and summarises with relay.agent.ask")
    # Setup: an earlier run's PR app is deleted, so every run is a fresh build (otherwise the bot rightly points at it).
    for old in [a for a in apps_of_person() if re.search(r"pull|\bprs?\b", (a["id"] + " " + a["name"]).lower())]:
        status, _ = http("DELETE", PLUGIN + f"/v1/apps/{old['id']}")
        s.notes.append(f"setup: deleted the earlier run's app {old['id']} “{old['name']}” ({status})")
    new_session(scn)
    before = {a["id"]: a.get("head") for a in apps_of_person()}
    post, final, rid = s.ask("Build me a Relay app that shows my open GitHub pull requests, loaded live through your GitHub "
                             "tools every time I open it, with a short summary at the top written by you.", Device(scn), limit=900, quiet=30)
    changed = [a for a in apps_of_person() if before.get(a["id"], "none") != a.get("head")]
    s.check("an app was pushed", bool(changed), [(a["id"], a.get("head")) for a in apps_of_person()])
    if not changed:
        return s.done()
    app = changed[0]
    files, head = app_files(app["id"])
    code = "\n".join(files.values())
    s.notes.append(f"app {app['id']} “{app['name']}” {head.get('id')}")
    # The bot may alias it (`const agent = window.relay?.agent; agent.call(…)`): look for relay.agent and the calls.
    uses_agent = re.search(r"relay\??\.agent\b", code) is not None
    mcp_calls = re.findall(r"\.call\(\s*['\"`](mcp__github__\w+)", code)
    s.check("its code calls the GitHub MCP through relay.agent.call (mcp__github__…)", uses_agent and bool(mcp_calls),
            short(re.findall(r".{0,40}(?:relay\??\.agent|\.call\().{0,60}", code), 400))
    s.check("its code summarises with relay.agent.ask", uses_agent and re.search(r"\.ask\(", code) is not None,
            short(re.findall(r".{0,40}\.ask\(.{0,60}", code), 300))
    s.notes.append("MCP tools the app calls: " + short(sorted(set(mcp_calls)), 300))
    open_app_as_person(app)
    text = ""
    for _ in range(12):
        time.sleep(5.0)
        text = screen_text()
        if re.search(r"(summar|pull request|PR)", text, re.I) and not re.search(r"loading", text, re.I):
            break
    shot(scn, "app", f"carol opens “{app['name']}”: PRs from the GitHub MCP and the summary by the bot")
    truth = my_open_prs()
    hits = [t for t in truth if t[:24].lower() in text.lower()]
    s.notes.append("screen: " + short(text, 600))
    s.notes.append("open PRs per gh on the Mac: " + short(truth, 400))
    s.check("the app shows the real open PRs (≥2 titles from GitHub's API on screen)", len(hits) >= 2, {"hits": hits, "screen": short(text, 300)})
    js = remote("apps", "do=state", timeout="20").get("extra", {}).get("agent", {})
    log = js.get("log", [])
    s.notes.append("device agent log: " + short(log[-8:], 900))
    s.check("the phone made the calls (call and ask answered ok in the device's agent log)",
            any(" call " in f" {l} " and ": ok in" in l for l in log) and any(" ask " in f" {l} " and ": ok in" in l for l in log), log[-8:])
    close_app_as_person()
    return s.done({"app": app["id"]})


def s13(scn="13"):
    s = Scenario(scn, "presence wake: Relay closed when the bot needs the browser; the bot continues by itself on relaunch")
    new_session(scn)
    url = "https://example.com/?wake=%d" % int(time.time())
    d = Device(scn, consent="allow")
    terminated = {"at": None}
    since = int(time.time() * 1000) - 500
    print(f"  carol: Open {url} in my browser and tell me its heading.  (Relay is terminated as soon as the post is sent)")
    post = type_message(f"Open {url} in my browser and tell me its heading.")
    subprocess.run(["xcrun", "simctl", "terminate", A.udid, BUNDLE], capture_output=True)
    terminated["at"] = time.time()
    d.note("Relay terminated right after the post reached the server")
    if not post:
        s.check("the post was sent", False)
        return s.done()
    row = user_row(post["id"])
    if not row:
        s.check("the bot took the turn", False)
        return s.done()
    rid, session, _ = row
    s.session, s.first_row = session, rid
    # The bot's turn while Relay is closed (no Device ticks: there is no app to read).
    newest = wait_idle(session, rid, None, quiet=15, limit=400)
    s.last_row = newest
    traj = trajectory(session, rid, newest)
    results = " ".join(e.get("text", "") for e in traj if e["kind"] == "result")
    s.check("the bot's browser command found Relay closed (client_unavailable)", "client_unavailable" in results, short(results, 300))
    s.check("a presence wake was registered", '"wake_registered": true' in results, short(results, 300))
    first_reply = final_answer(since / 1000)
    s.notes.append("bot while Relay was closed: " + short(first_reply, 300))
    s.asks.append({"asked": f"Open {url} in my browser and tell me its heading.", "post_id": post["id"], "session": session, "row": rid,
                   "replies": [p["message"] for p in bot_posts(since)], "relay_closed": True})
    time.sleep(20)
    s.notes.append("Relay stayed closed %.0f s" % (time.time() - terminated["at"]))
    relaunched = time.time()
    relaunch_app()
    d.note("Relay relaunched")
    injected = wait_injected(session, newest, d, limit=120)
    s.check("the bot was woken by itself after the relaunch (an injected [relay_browser] turn)", injected is not None)
    if injected:
        content = db_rows("select content, timestamp from messages where id = ?", (injected,))
        s.notes.append("woken %.1f s after the relaunch: %s" % (content[0][1] - relaunched, short(content[0][0], 200)))
        d.session, d.row = session, injected
        newest = wait_idle(session, injected, d, quiet=20, limit=400)
        s.last_row = newest
        traj = trajectory(session, injected, newest)
        opened = [e for e in traj if e["kind"] == "result" and e.get("tool") == "client_browser_open"]
        s.check("in the woken turn the bot opened the page on the phone", any('"ok": true' in e.get("text", "") for e in opened), short(opened, 300))
        st = browser_state()
        s.check("Relay's browser shows the page", bool(st.get("browsersOnStack") or st.get("browsersMinimized")), st)
        shot(scn, "browser", "After the relaunch the woken bot opened example.com in carol's Relay browser")
        final = final_answer(relaunched)
        s.check("the bot answered the question (Example Domain)", "example domain" in final.lower(), final)
        s.asks[-1]["after_wake"] = {"replies": [p["message"] for p in bot_posts(int(relaunched * 1000))], "final": final}
    go_to_dm()
    shot(scn, "chat", "The DM: the request, the bot's note that Relay was closed, and its answer after the wake")
    return s.done({"device": d.events})


def widget_tiles():
    return {t["item"]: t["frame"] for t in remote("apps", "do=widgets", timeout="30").get("extra", {}).get("tiles", [])}


def widget_js(app_id, widget, code):
    return remote("apps", "do=widget-js", "app=" + app_id, "widget=" + widget, "code=" + code, timeout="30").get("extra", {}).get("value")


def s14(scn="14"):
    s = Scenario(scn, "a widget for an existing app through the DM: relay.json, an interactive log-a-glass widget, the tab")
    apps = apps_of_person()
    water = next((a for a in apps if a["id"] == "water-tracker"), None) or next((a for a in apps if "water" in a["id"] or "hydrat" in a["name"].lower()), None)
    if not water:
        s.check("carol has a water tracker", False)
        return s.done()
    # Setup: a run before this one left the widget there (the bot then rightly says it exists): roll the tracker back to
    # its newest version without widgets, so every run asks for a new one. carol's log is in localStorage and stays.
    _, info = http("GET", PLUGIN + f"/v1/apps/{water['id']}")
    versions = info.get("versions") or []
    if versions and versions[-1].get("widgets"):
        plain = [v for v in versions if not v.get("widgets")]
        if plain:
            status, _ = http("POST", PLUGIN + f"/v1/apps/{water['id']}/rollback", {"version": plain[-1]["id"], "message": "campaign 14 setup: no widgets"})
            s.notes.append(f"setup: rolled back to {plain[-1]['id']} (no widgets) ({status})")
            remote("apps", "do=pull", timeout="30")
            time.sleep(1.5)
    files0, head0 = app_files(water["id"])
    s.notes.append(f"before: {water['id']} “{water['name']}” {head0.get('id')}, files {sorted(files0)}")
    new_session(scn)
    post, final, rid = s.ask("Can you add a widget for my water tracker to my Apps tab? A small one that shows how many glasses "
                             "I've had today, with a button to log a glass right from the widget.", Device(scn), limit=900, quiet=30)
    files, head = app_files(water["id"])
    s.check("the bot pushed a new version of the existing water tracker (no new app)", head.get("id") != head0.get("id"), {"before": head0.get("id"), "after": head.get("id")})
    manifest = {}
    try:
        manifest = json.loads(files.get("relay.json") or "{}")
    except ValueError as e:
        s.notes.append("relay.json is not JSON: " + str(e))
    widgets = manifest.get("widgets") or []
    s.notes.append("relay.json: " + short(manifest, 500))
    s.check("relay.json declares a widget whose entry is in the version", bool(widgets) and all(w.get("entry", "").lstrip("/") in files for w in widgets), short(manifest, 300))
    w = next((x for x in widgets if "s" in (x.get("sizes") or [])), widgets[0] if widgets else {})
    s.check("the widget is small and interactive (a button on the tile)", "s" in (w.get("sizes") or []) and w.get("interactive") is True, w)
    entry = files.get(w.get("entry", "").lstrip("/"), "")
    s.check("the widget page has a control and calls relay.widget.ready()", re.search(r"<button|data-relay-action", entry) is not None and re.search(r"widget\??\.ready\(", entry) is not None, short(entry, 300))
    # The push's whole result from state.db (the trajectory's texts are cut short).
    pushes = [r[0] for r in db_rows("select content from messages where session_id = ? and id >= ? and role = 'tool' and content like '%\"phone\"%' and content like '%\"app\": \"' || ? || '\"%'", (s.session, s.first_row or 0, water["id"]))] if s.session else []
    reports = []
    for text in pushes:
        try:
            # A push with a screenshot is the JSON and then a line about the attached image.
            reports.append(json.JSONDecoder().raw_decode(text.lstrip())[0].get("phone", {}))
        except ValueError:
            pass
    s.notes.append("push phone reports: " + short(reports, 900))
    s.check("the push's phone report covered the widget (rendered on the phone)", any(any(x.get("id") == w.get("id") and x.get("rendered") for x in r.get("widgets") or []) for r in reports), short(pushes, 300))
    if not w:
        return s.done({"app": water["id"]})
    remote("apps", "do=tab")
    remote("apps", "do=pull", timeout="30")
    time.sleep(2.0)
    placed = [i for i in remote("apps", "do=state", timeout="30").get("extra", {}).get("layout", []) if i.startswith(f"widget:{water['id']}/{w['id']}")]
    s.check("the tab shows the new widget", bool(placed), remote("apps", "do=state").get("extra", {}).get("layout"))
    remote("apps", "do=reveal", "app=" + water["id"], "widget=" + w["id"])
    time.sleep(2.5)
    shot(scn, "tab", "The Apps tab with the bot's new water widget")
    frame = widget_tiles().get(placed[0]) if placed else None
    store = "return JSON.stringify(Object.fromEntries(Object.entries(localStorage)))"
    before = widget_js(water["id"], w["id"], store)
    rect = widget_js(water["id"], w["id"], "const b = document.querySelector('button, [data-relay-action]'); if (!b) return null; const r = b.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]")
    if frame and rect:
        tap_frame({"x": frame[0] + rect[0] - 1, "y": frame[1] + rect[1] - 1, "width": 2, "height": 2})
        time.sleep(1.5)
    after = widget_js(water["id"], w["id"], store)
    s.notes.append("app storage before / after carol's tap on the widget: " + short(before, 300) + " / " + short(after, 300))
    s.check("carol's real tap on the widget's button logged a glass in the app's storage (the tab stays)", bool(before is not None and after and after != before) and state().get("top") != "RelayAppScreen", {"before": before, "after": after})
    shot(scn, "tab-after-tap", "After carol's tap on the widget's button")
    # Open the app from the widget (the debug remote's tap: the UI's path, with the morph) and read its screen.
    remote("apps", "do=tap", "app=" + water["id"], "widget=" + w["id"])
    time.sleep(3.5)
    text = screen_text()
    shot(scn, "app", "The water tracker opened from its widget")
    s.notes.append("app screen: " + short(text, 400))
    st = remote("apps", "do=state").get("extra", {})
    s.check("the widget opened the app (morph)", st.get("top") == "RelayAppScreen" and st.get("openApp") == water["id"], {"top": st.get("top"), "open": st.get("openApp")})
    close_app_as_person()
    return s.done({"app": water["id"], "widget": w})


def tg_widgets():
    return remote("tgwidget", "do=state", timeout="30").get("extra", {}).get("widgets", [])


def s15(scn="15"):
    """A Telegram-format widget in the chat (docs/relay-telegram-widgets.md): carol asks for a lunch poll; the bot
    posts it with relay_widget_post (an ask handler); Relay draws it natively; carol taps an option (real AXe taps); the
    handler answers and changes the counts; then she asks the bot to add an option, which it does with
    relay_widget_update. Needs the relaybrowser profile with the relay_widgets toolset and plugin 0.8.0."""
    s = Scenario(scn, "a Telegram-format poll widget in the DM: posted by the bot, voted with a tap, changed by asking")
    # Into the bot's DM first (a smoke run may have left Relay in another chat).
    remote("chat", "query=dm:" + BOT_NAME)
    time.sleep(2.0)
    new_session(scn)
    since = int(time.time() * 1000) - 500
    post, final, rid = s.ask("Make me a quick lunch poll right here in our chat as a widget: Pizza, Sushi or Salad. I want "
                             "to vote by tapping an option and see the counts change.", Device(scn), limit=600, quiet=20)
    widgets = [p for p in bot_posts(since) if ((p.get("props") or {}).get("relay_widget"))]
    s.check("the bot posted a widget (relay_widget props) in the DM", bool(widgets), [p.get("message") for p in bot_posts(since)])
    if not widgets:
        return s.done()
    wpost = widgets[-1]
    prop = wpost["props"]["relay_widget"]
    html = prop.get("html", "")
    s.notes.append(f"widget post {wpost['id']}: caption {short(wpost.get('message'), 80)}, {len(html.encode())} bytes, "
                   f"zlib {len(zlib.compress(html.encode(), 9))}, allow_queries {prop.get('allow_queries')}, public_data {short(prop.get('public_data'), 200)}")
    s.check("the widget allows requests (a tap reaches the bot)", prop.get("allow_queries") is True, prop)
    s.check("it fits Telegram's 4 KB compressed limit", len(zlib.compress(html.encode(), 9)) <= 4096, len(zlib.compress(html.encode(), 9)))
    remote("chat", "query=dm:" + BOT_NAME)
    time.sleep(3.0)
    w = next((x for x in tg_widgets() if x.get("post_id") == wpost["id"]), {})
    s.check("Relay draws it natively in the bubble (live, a height)", w.get("live") and (w.get("reported_height") or 0) >= 50, w)
    shot(scn, "poll", "The bot's poll widget in the DM, drawn by Telegram's runtime")
    before = prop.get("public_data")
    # carol taps down the widget's middle until one tap sends a request (a row of the poll).
    frame = w.get("window_frame") or []
    sent = False
    if len(frame) == 4:
        for frac in (0.35, 0.5, 0.65, 0.8, 0.25):
            axe("tap", "-x", frame[0] + frame[2] / 2, "-y", frame[1] + frame[3] * frac)
            time.sleep(1.5)
            log = next((x for x in tg_widgets() if x.get("post_id") == wpost["id"]), {}).get("bridge") or []
            if any(e.startswith("request:") for e in log):
                sent = True
                break
    s.check("carol's tap sent a request to the bot", sent, w)
    answer = []
    for _ in range(20):
        answer = [e for e in (next((x for x in tg_widgets() if x.get("post_id") == wpost["id"]), {}).get("bridge") or []) if e.startswith("answer:")]
        if answer:
            break
        time.sleep(1.0)
    s.notes.append("bridge: " + short(answer, 300))
    s.check("the request was answered (not TIMEOUT or FAILED)", answer and answer[-1].startswith("answer:answered"), answer)
    time.sleep(2.0)
    _, now = http("GET", f"/api/v4/posts/{wpost['id']}")
    after = ((now.get("props") or {}).get("relay_widget") or {}).get("public_data")
    s.notes.append(f"public_data before {short(before, 200)} / after {short(after, 200)}")
    s.check("the vote changed the widget's shared state (the counts)", after and after != before, {"before": before, "after": after})
    s.check("the post is not marked edited", now.get("edit_at") == 0, now.get("edit_at"))
    shot(scn, "voted", "After carol's tap: the counts changed")
    post, final, rid = s.ask("Please add Burgers as a fourth option to that poll.", Device(scn), limit=400, quiet=20)
    _, now2 = http("GET", f"/api/v4/posts/{wpost['id']}")
    after2 = ((now2.get("props") or {}).get("relay_widget") or {}).get("public_data") or ""
    s.check("the bot changed the same widget's state (relay_widget_update), not a new post", "burger" in after2.lower(), after2)
    time.sleep(2.0)
    w2 = next((x for x in tg_widgets() if x.get("post_id") == wpost["id"]), {})
    s.check("the running widget got it without a restart (same view)", w2.get("view_id") == w.get("view_id") and w2.get("update_at") == now2.get("update_at"), {"before": w.get("view_id"), "after": w2.get("view_id")})
    shot(scn, "updated", "The poll with Burgers added by the bot")
    # No friction: the widget is written inline (relay_widget_post / _update), never through the Mac's shell or files,
    # which need the person's approval in the chat and slow the turn.
    traj = trajectory(s.session, s.first_row, s.last_row) if s.session and s.first_row else []
    local = [e["tool"] for e in traj if e["kind"] == "call" and (e["tool"] or "") in ("terminal", "write_file", "execute_code", "patch", "process")]
    approvals = [e for ask in s.asks for e in (ask.get("device") or []) if "approve" in str(e).lower()]
    seconds = [ask.get("seconds") for ask in s.asks]
    s.notes.append(f"turn times: {seconds} s; local tools: {local}; approval prompts: {len(approvals)}")
    s.check("no terminal or file tools in the bot's turns", not local, local)
    s.check("no approval prompt for carol", not approvals, approvals)
    # The caption cannot change after posting: it must not list the options (it would be wrong after "add Burgers").
    _, latest = http("GET", f"/api/v4/posts/{wpost['id']}")
    caption = (latest or {}).get("message", "")
    listed = [o for o in ("Pizza", "Sushi", "Salad", "Burgers") if o.lower() in caption.lower()]
    s.check("the caption stays true after the change (lists no options)", not listed, caption)
    return s.done({"post": wpost["id"], "turn_seconds": seconds})


# -------------------------------------------------- 15, 16: offscreen (docs/relay-agent-offscreen.md)

def chat_elsewhere(stop, out, other):
    """While the bot works: carol goes to another chat and keeps writing there (AXe), noting where she is."""
    remote("chat", "query=" + other)
    time.sleep(2.0)
    n = 0
    def sample():
        # Where carol is and what the chip shows, every 2 s while the bot works (its page work may last seconds).
        while not stop.is_set():
            st = state()
            out["states"].append({k: st.get(k) for k in ("top", "browsersOnStack", "stage", "chipVisible", "consentVisible")})
            stop.wait(2.0)
    threading.Thread(target=sample, daemon=True).start()
    while not stop.is_set() and n < 4:
        f = element(label="Start ")
        tap_frame(f) if f else axe("tap", "-x", 200, "-y", 837)
        time.sleep(0.6)
        text = f"(offscreen test {n + 1}: carol keeps chatting while the bot works)"
        axe("type", text)
        time.sleep(0.4)
        f = element(label="Send")
        tap_frame(f) if f else axe("tap", "-x", 353, "-y", 826)
        out["sent"].append(text)
        if n == 1:
            shot(out["scn"], "chatting-elsewhere", "carol writes in another chat while the bot browses offscreen; the chip shows it")
        n += 1
        stop.wait(12.0)


def s16(scn="16"):
    s = Scenario(scn, "offscreen: the bot researches a real site while carol keeps chatting elsewhere")
    new_session(scn)
    device = Device(scn, consent="allow")
    out = {"scn": scn, "states": [], "sent": []}
    stop = threading.Event()
    other = os.environ.get("CAMPAIGN_OTHER_CHAT", "dm:dave")
    since = int(time.time() * 1000)

    def until(rows):
        # Once the bot has started on the phone, carol leaves for another chat (once).
        if not out.get("left") and any(r[1] == "assistant" and "client_browser_open" in (r[2] or "") for r in rows):
            out["left"] = True
            threading.Thread(target=chat_elsewhere, args=(stop, out, other), daemon=True).start()
        return False
    post, final, rid = s.ask("In my browser, open the Wikipedia article on the Hubble Space Telescope and tell me two things "
                             "from it: the launch date and the diameter of its main mirror. Answer briefly with the source.",
                             device, limit=900, until=until)
    stop.set()
    time.sleep(2.0)
    opened = [e for e in calls(s) if e["tool"] in ("client_browser_open", "client_browser_navigate")]
    s.check("the bot worked in carol's Relay browser", len(opened) >= 1, [e["args"] for e in opened])
    f = final.lower()
    s.check("the answer: launched 1990, a 2.4 m mirror", "1990" in f and ("2.4" in f or "94.5" in f or "2,4" in f), final)
    states = out["states"]
    s.check("carol stayed in her other chat the whole time (no browser pushed)", states and all(x.get("top") == "ChatControllerImpl" and not x.get("browsersOnStack") for x in states), states)
    s.check("the chip showed the bot's work while she chatted", any(x.get("chipVisible") for x in states), states)
    s.check("her messages went out meanwhile (at least one; the bot may finish within one 12 s round)", len(out["sent"]) >= 1, out["sent"])
    go_to_dm()
    shot(scn, "chat", "The DM: the bot's answer")
    return s.done({"chatted_elsewhere": out})


def s17(scn="17"):
    s = Scenario(scn, "offscreen: a login wall, the bot asks in its own words, carol signs in from the request card")
    new_session(scn)
    try:
        # The session test site must be up (the bot's page meets its sign-in form: Relay's browser has no session there
        # unless an earlier run signed in; the check below needs the login wall, see the notes).
        urllib.request.urlopen("http://127.0.0.1:8894/login", timeout=5)
    except Exception as e:
        s.notes.append(f"the session test site did not answer: {e}")
    # Setup, not the bot's behaviour: signed out of the test site in Relay's browser, so the bot meets the login wall.
    setup_command("open", {"url": "http://127.0.0.1:8894/logout"})
    setup_command("close", {})
    seen = {}

    def on_handover(device, st):
        seen["message"] = st.get("handOverMessage")
        seen["card"] = st.get("requestCard")
        time.sleep(1.0)
        ok = axe_py("tap-text", "Password").returncode == 0
        time.sleep(0.6)
        axe("type", "relay")
        time.sleep(0.4)
        shot(device.scn, "signing-in", "carol signs in on the page the bot handed her, under its request card")
        ok2 = axe_py("tap-text", "Sign in", "--exact").returncode == 0 or tap(label="Sign in")
        time.sleep(3.0)
        shot(device.scn, "signed-in", "carol signed in; the request card still offers Done")
        ok3 = tap("relay-agent-request-done") or tap("relay-agent-browser-done", text="Done")
        device.note(f"carol signed in (password field {ok}, Sign in {ok2}) and tapped Done ({ok3})")
    device = Device(scn, consent="allow", on_handover=on_handover)
    post, final, rid = s.ask("Open http://127.0.0.1:8894/account in my browser and tell me my balance there.", device, limit=900,
                             until=lambda rows: False)
    hand = [e for e in calls(s) if e["tool"] == "client_browser_hand_over"]
    msg = ""
    if hand:
        try:
            msg = (json.loads(hand[0]["args"]) if isinstance(hand[0]["args"], str) else hand[0]["args"]).get("message", "")
        except Exception:
            msg = str(hand[0]["args"])
    s.check("the bot handed the page over at the login wall", bool(hand), [e["args"] for e in hand])
    s.check("with a message in its own words", bool(msg and len(msg) > 15), msg)
    s.check("the request card showed that message", seen.get("card") and msg and msg[:30] in (seen.get("card") or ""), seen)
    s.check("after Done the bot read the balance (42)", "42" in final, final)
    go_to_dm()
    shot(scn, "chat", "The DM: the balance after carol signed in")
    return s.done({"handover_message": msg, "request_card": seen.get("card")})


def person_session_token():
    """carol's own session (her replies are her posts): RELAY_PERSON_MM_TOKEN, else a login with the dev server's seeded
    password (infra/dev-server/.env). Never printed."""
    if os.environ.get("RELAY_PERSON_MM_TOKEN"):
        return os.environ["RELAY_PERSON_MM_TOKEN"]
    # The dev server's .env is not checked in: RELAY_DEV_SERVER_ENV, else this checkout's, else a sibling's.
    # (mmdev's is the integration checkout's, ../ios-device.)
    candidates = [os.environ.get("RELAY_DEV_SERVER_ENV", ""), os.path.join(TOOLS, "..", "infra", "dev-server", ".env"),
                  os.path.join(TOOLS, "..", "..", "ios-device", "infra", "dev-server", ".env"),
                  os.path.expanduser("~/Developer/tg-mattermost-client/infra/dev-server/.env")]
    env_path = next(p for p in candidates if p and os.path.exists(p))
    env = dict(l.strip().split("=", 1) for l in open(env_path) if "=" in l and not l.startswith("#"))
    _, me = http("GET", f"/api/v4/users/{A.user}")
    req = urllib.request.Request(A.base.rstrip("/") + "/api/v4/users/login", method="POST",
                                 data=json.dumps({"login_id": me.get("username", "carol"), "password": env["SEED_USER_PASSWORD"]}).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return r.headers["Token"]


def analyze_s18(entries, since, port_a, port_b):
    """Scenario 18's verdict from the device's command log: only entries at or after `since` (ms, before carol's
    replies) count, and the two tasks are the task keys whose commands began after the replies (exactly two, or the
    analysis fails). Returns a dict: the two task keys (by site), their spans, each task's sites, whether they overlap,
    the errors that must not happen, and `problems` (why the tasks could not be told apart)."""
    entries = sorted((e for e in entries if e.get("t", 0) >= since), key=lambda e: e.get("t", 0))
    started = []
    for e in entries:
        k = e.get("task") or ""
        if e.get("phase") == "start" and k and not k.endswith("/") and k != "/*" and k not in started:
            started.append(k)
    by_task = {k: [e for e in entries if e.get("task") == k] for k in started}
    spans = {k: (min(e["t"] for e in v), max(e["t"] for e in v)) for k, v in by_task.items() if v}
    site_of = {k: sorted({(e.get("url") or "").split("/")[2] for e in v if e.get("phase") == "end" and (e.get("url") or "").startswith("http")})
               for k, v in by_task.items()}
    a_host, b_host = f"127.0.0.1:{port_a}", f"127.0.0.1:{port_b}"
    problems = []
    if len(started) != 2:
        problems.append(f"{len(started)} tasks began after carol's replies (expected 2): {started}")
    task_a = next((k for k in started if a_host in site_of.get(k, [])), None)
    task_b = next((k for k in started if b_host in site_of.get(k, []) and k != task_a), None)
    if not (task_a and task_b):
        problems.append(f"no task per site: {site_of}")
    # Real overlap: a command of one task started while a command of the other was in flight (each command's own
    # start and end entries, by id), not just the tasks' spans crossing.
    def intervals(k):
        starts = {e.get("id"): e["t"] for e in by_task.get(k, []) if e.get("phase") == "start"}
        ends = {e.get("id"): e["t"] for e in by_task.get(k, []) if e.get("phase") == "end"}
        return [(starts[i], ends[i], i) for i in starts if i in ends]
    in_flight = []
    if not problems:
        for sa, ea, ia in intervals(task_a):
            for sb, eb, ib in intervals(task_b):
                if sa < eb and sb < ea:
                    in_flight.append({"a": ia, "a_ms": [sa, ea], "b": ib, "b_ms": [sb, eb]})
    overlap = bool(in_flight)
    cross_talk = bool(not problems and (set(site_of[task_a]) - {a_host} or set(site_of[task_b]) - {b_host}))
    errors = [e for e in entries if e.get("phase") == "end" and e.get("task") in started and e.get("error") in ("person_in_control", "stopped", "busy")]
    return {"task_a": task_a, "task_b": task_b, "tasks": started, "spans": spans, "sites_by_task": site_of,
            "overlap": overlap, "overlapping_commands": in_flight[:5], "cross_talk": cross_talk, "errors": errors, "problems": problems, "entries": entries}


def reanalyze_s18(path):
    """`--reanalyze <results.json>`: scenario 18's analysis again on a saved run (no device, no bot)."""
    run = json.load(open(path)).get("18") or {}
    sent = run.get("sent") or {}
    since = run.get("since") or (min(v.get("at", 0) for v in sent.values()) - 2000 if sent else 0)
    nonces = run.get("nonces") or {}
    r = analyze_s18(run.get("command_log") or [], since, nonces["site_a"]["port"], nonces["site_b"]["port"])
    verdict = {"since": since, "tasks": r["tasks"], "task_a": r["task_a"], "task_b": r["task_b"], "spans": r["spans"],
               "sites_by_task": r["sites_by_task"], "overlap": r["overlap"], "overlapping_commands": r["overlapping_commands"], "cross_talk": r["cross_talk"],
               "errors": r["errors"], "problems": r["problems"],
               "pass": not r["problems"] and r["overlap"] and not r["cross_talk"] and not r["errors"]}
    print(json.dumps(verdict, indent=1))
    return verdict


def s18(scn="18"):
    """Parallel tasks (docs/relay-agent-tasks.md, "The real-model scenario"): carol asks the bot in two threads of her
    DM at the same moment (replies under two existing root posts), each about a page with a nonce made for this run
    (tools/relay-agent-tasks-sites.py: site A's code word, site B's number). Pass: both answers carry the right nonce;
    the device's command log shows the two tasks' commands overlapping in time; every result of a task is on its own
    site; no person_in_control, stopped or busy. The stacked chip and the list are shot while both run. Answers come
    flat in the DM (the relaybrowser profile has no thread reply mode): they are matched by content."""
    import importlib.util
    s = Scenario(scn, "parallel tasks: two threads of carol's DM ask at the same moment; two pages, no cross-talk")
    spec = importlib.util.spec_from_file_location("relay_agent_tasks_sites", os.path.join(TOOLS, "relay-agent-tasks-sites.py"))
    sites_module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(sites_module)
    sites = sites_module.TaskSites(int(os.environ.get("CAMPAIGN_SITE_A_PORT", "8893")), int(os.environ.get("CAMPAIGN_SITE_B_PORT", "8919")))
    info = sites.describe()
    save_json("s18-nonces.json", info)
    print(f"  sites: A {sites.url_a}  B {sites.url_b}")
    person = person_session_token()
    # Two existing root posts of the DM, older than a minute (a reply makes a thread; a new root would start a turn).
    _, listed = http("GET", f"/api/v4/channels/{A.channel}/posts?per_page=200")
    roots = sorted((p for p in (listed.get("posts") or {}).values() if not p.get("root_id") and p.get("create_at", 0) < (time.time() - 60) * 1000),
                   key=lambda p: p["create_at"], reverse=True)
    if len(roots) < 2:
        s.check("two root posts exist in the DM", False, len(roots))
        sites.stop()
        return s.done()
    root_a, root_b = roots[0]["id"], roots[1]["id"]
    asks = {"A": f"Open {sites.url_a} in my browser and tell me the code word on that page.",
            "B": f"Open {sites.url_b} in my browser and tell me the number in the table (the row Number)."}
    device = Device(scn, consent="allow")
    since = int(time.time() * 1000) - 500
    sent = {}

    def reply(which, root):
        st, post = http("POST", "/api/v4/posts", {"channel_id": A.channel, "root_id": root, "message": asks[which]}, token=person)
        sent[which] = {"status": st, "id": post.get("id"), "at": int(time.time() * 1000), "root": root}
    threads = [threading.Thread(target=reply, args=("A", root_a)), threading.Thread(target=reply, args=("B", root_b))]
    for t in threads:
        t.start()
    for t in threads:
        t.join(30)
    print(f"  carol replied in two threads: {json.dumps({k: (v['status'], v['at']) for k, v in sent.items()})}")
    log, shots_taken = {}, set()
    found = {"A": None, "B": None}
    began = time.time()
    while time.time() - began < float(os.environ.get("CAMPAIGN_S18_LIMIT", "600")):
        st = device.tick() or {}
        for entry in st.get("commandLog") or []:
            log[(entry.get("id"), entry.get("phase"))] = entry
        # This run's tasks only: those whose commands began after carol's replies (older tasks may still be listed).
        ours = {e.get("task") for e in log.values() if e.get("phase") == "start" and e.get("t", 0) >= since and not (e.get("task") or "").endswith("/")}
        live = [t for t in st.get("tasks") or [] if t.get("live") and t.get("key") in ours]
        if len(live) >= 2 and "stack" not in shots_taken and st.get("chipVisible"):
            shots_taken.add("stack")
            shot(scn, "stack", "both tasks live: the chip as a stack with the count")
            remote("agent-browser", "do=task-list", "on=1")
            time.sleep(1.0)
            shot(scn, "list", "the task list while both run: one row per task")
            remote("agent-browser", "do=task-list", "on=0")
        for p in bot_posts(since):
            text = p.get("message", "")
            if sites.word in text:
                found["A"] = found["A"] or text
            if str(sites.number) in text:
                found["B"] = found["B"] or text
        if found["A"] and found["B"]:
            break
        time.sleep(2.0)
    st = state()
    for entry in st.get("commandLog") or []:
        log[(entry.get("id"), entry.get("phase"))] = entry
    sites.stop()
    r = analyze_s18(list(log.values()), since, sites.port_a, sites.port_b)
    entries, spans, site_of, overlap, errors = r["entries"], r["spans"], r["sites_by_task"], r["overlap"], r["errors"]
    s.check("carol's two replies went out at the same moment", all(v["status"] == 201 for v in sent.values()) and abs(sent.get("A", {}).get("at", 0) - sent.get("B", {}).get("at", 9e12)) < 3000, sent)
    s.check(f"the answer in thread A carries the code word ({sites.word})", bool(found["A"]), found["A"])
    s.check(f"the answer in thread B carries the number ({sites.number})", bool(found["B"]), found["B"])
    s.check("two tasks began after carol's replies, one per site", not r["problems"], r["problems"] or site_of)
    s.check("their commands overlapped: one task's command ran while the other's was in flight (the device's command log)", overlap, r["overlapping_commands"] or spans)
    s.check("no cross-talk: every result of a task is on its own site", not r["problems"] and not r["cross_talk"], site_of)
    s.check("no person_in_control, stopped or busy", not errors, errors[:3])
    s.check("the stacked chip and the list were shot while both ran", "stack" in shots_taken, sorted(shots_taken))
    go_to_dm()
    shot(scn, "chat", "The DM: the two answers")
    return s.done({"nonces": info, "sent": sent, "since": since, "tasks": r["tasks"], "spans": spans, "sites_by_task": site_of,
                   "command_log": entries[-120:], "answers": found})


SCENARIOS = {"1": s1, "2": s2, "3": s3, "4": s4, "5": s5, "6a": s6a, "6b": s6b, "6c": s6c, "7": s7, "9": s9,
             "10": s10, "11": s11, "12": s12, "13": s13, "14": s14, "15": s15, "16": s16, "17": s17, "18": s18, "8a": lambda: s8("8a", "relaunch"), "8b": lambda: s8("8b", "ws"), "8c": lambda: s8("8c", "stop")}
# Only when asked for (--only 4b): see the docstring.
OPTIONAL = {"4b": lambda: s4("4b", during_open=True)}



def main():
    global A, TOKEN, BOT_ID, BOT_NAME
    if len(sys.argv) == 3 and sys.argv[1] == "--reanalyze":
        # Scenario 18's analysis on a saved results.json (no device, no bot): exit 0 when it passes.
        sys.exit(0 if reanalyze_s18(sys.argv[2])["pass"] else 1)
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid", required=True)
    ap.add_argument("--user", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--state-db", required=True)
    ap.add_argument("--shots", required=True)
    ap.add_argument("--axe", default=os.environ.get("AXE"))
    ap.add_argument("--base", default=os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065"))
    ap.add_argument("--only", help="comma-separated scenario ids (default: all, in order)")
    A = ap.parse_args()
    TOKEN = os.environ.get("RELAY_BROWSER_MM_TOKEN") or open(os.environ["RELAY_BROWSER_MM_TOKEN_FILE"]).read().strip()
    os.makedirs(A.shots, exist_ok=True)
    _, me = http("GET", "/api/v4/users/me")
    BOT_ID, BOT_NAME = me["id"], me["username"]
    wanted = [x.strip() for x in A.only.split(",")] if A.only else list(SCENARIOS)
    keys = []
    for scn in wanted:
        key = "2" if scn.startswith("2") else scn
        if (key in SCENARIOS or key in OPTIONAL) and key not in keys:
            keys.append(key)
    # A headless simulator delivers AXe's touches and captures screenshots on a display refresh: on a screen where
    # nothing moves (a sheet, the keyboard put away) both waited minutes. The app's debug remote keeps frames coming.
    remote("agent-browser", "do=frames", "on=1")
    try:
        for key in keys:
            (SCENARIOS.get(key) or OPTIONAL[key])()
    finally:
        remote("agent-browser", "do=frames", "on=0")


if __name__ == "__main__":
    main()
