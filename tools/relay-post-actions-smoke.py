#!/usr/bin/env python3
"""Agent approval buttons on the dev server (docs/relay-post-actions.md), without a model.

A dedicated demo bot (not one a Hermes gateway serves) posts the two shapes Hermes sends when it needs a person's OK
before a dangerous command, and plays Hermes's part of the answer:

- `text`: the typed prompt Hermes posts while `mattermost.approval_buttons` is off (its default). Relay shows its
  commands as buttons; a tap posts `/approve`, `/approve session`, `/approve always` or `/deny` in the prompt's
  thread. The bot answers the first such post after the prompt as Hermes does ("✅ ..." or "❌ ...").
- `card`: Hermes's approval card (`approval_buttons: true`): Allow Once / Deny as interactive message buttons whose
  `integration.url` is the Relay Agents plugin's `/plugins/org.relaychat.agents/v1/exec-approval`. The server runs
  the plugin in-process; the plugin sends `custom_org.relaychat.agents_exec_approval` over the WebSocket to the bot
  that posted the card. The bot then patches the card to "✅ Approved once" / "❌ Denied", as Hermes does.

Usage (tokens are read from files and never printed):
  --setup                         create the demo bot on the dev server (mmctl --local in the container) and write
                                  its token to --bot-token-file
  --post text|card                post one example to --channel (dm:<username> or a channel id), --root for a thread
  --serve                         play Hermes's part until interrupted (or --serve-seconds)
  --ask-bot TEXT --bot USERNAME   a real agent (e.g. the relaybrowser Hermes bot): posts TEXT as the person in the bot's
                                  DM and waits for its approval prompt; prints the prompt's post id and choices
  --watch POST_ID                 prints the posts after POST_ID in its channel and thread as they arrive (the agent's
                                  answer after a tap), for --watch-seconds
  --server-check                  the server path through the API (not the client's logic, which is unit-tested): posts both shapes in the DM and in a thread,
                                  answers as the person (--person-session-file), checks the plugin's event reached
                                  the bot and the posts were updated; prints a JSON report
"""
import argparse, base64, json, os, re, secrets, socket, subprocess, sys, threading, time, urllib.error, urllib.request

PLUGIN = "org.relaychat.agents"
EVENT = f"custom_{PLUGIN}_exec_approval"
CONTAINER = "mmdev-mattermost-1"
BOT = "relay-actions-demo"
COMMAND = "rm -rf /tmp/relay-approval-demo"

TEXT_PROMPT = (
    "⚠️ **Hermes wants to run a command that needs your OK**\n```\n" + COMMAND + "\n```\n"
    "Why it was flagged: recursive delete\n\n"
    "Reply `/approve` to run it once, `/approve session` to allow this pattern for the rest of this session, "
    "`/approve always` to allow it permanently, or `/deny` to cancel.\n"
    "If you don't answer within 5 minutes it will NOT run.")
CARD_TEXT = (
    "⚠️ **Hermes wants to run a command that needs your OK**\n```\n" + COMMAND + "\n```\n"
    "Why it was flagged: recursive delete\nIf you don't answer within 5 minutes it will NOT run.\n\n`/approve` / `/deny`")
RESOLVED = {"once": "✅ Approved once", "deny": "❌ Denied"}
TEXT_ANSWERS = {
    "approve": "✅ Command approved. Running it now.",
    "approve session": "✅ Command approved for this session. Running it now.",
    "approve always": "✅ Command approved permanently. Running it now.",
    "deny": "❌ Command denied. I won't run it.",
}


def http(base, token, method, path, body=None, timeout=30):
    req = urllib.request.Request(base + "/api/v4" + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json",
                                          "X-Requested-With": "XMLHttpRequest"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"message": raw.decode(errors="replace")[:300]}


def read_token(path):
    with open(os.path.expanduser(path)) as f:
        return f.read().strip()


class WebSocket:
    """A minimal ws:// client (the dev server is plain HTTP on 127.0.0.1): text frames, pings answered."""

    def __init__(self, base, token):
        m = re.match(r"http://([^:/]+)(?::(\d+))?", base)
        if not m:
            raise SystemExit("--base must be http://host:port")
        host, port = m.group(1), int(m.group(2) or 80)
        self.sock = socket.create_connection((host, port), timeout=10)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET /api/v4/websocket HTTP/1.1\r\nHost: {host}:{port}\r\nUpgrade: websocket\r\n"
                           f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
                           f"Authorization: Bearer {token}\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise SystemExit("websocket: connection closed during the handshake")
            head += chunk
        status = head.split(b"\r\n", 1)[0]
        if b" 101 " not in status:
            raise SystemExit("websocket: " + status.decode(errors="replace"))
        self.buffer = head.split(b"\r\n\r\n", 1)[1]
        self.sock.settimeout(1.0)

    def _read(self, n):
        while len(self.buffer) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError
            self.buffer += chunk
        out, self.buffer = self.buffer[:n], self.buffer[n:]
        return out

    def _send(self, opcode, payload):
        mask = os.urandom(4)
        n = len(payload)
        header = bytes([0x80 | opcode])
        if n < 126:
            header += bytes([0x80 | n])
        elif n < 65536:
            header += bytes([0x80 | 126]) + n.to_bytes(2, "big")
        else:
            header += bytes([0x80 | 127]) + n.to_bytes(8, "big")
        self.sock.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def events(self, until):
        """Yields decoded JSON messages until the monotonic deadline `until`."""
        message = b""
        while time.monotonic() < until:
            try:
                b0, b1 = self._read(2)
            except socket.timeout:
                continue
            opcode, n = b0 & 0x0F, b1 & 0x7F
            if n == 126:
                n = int.from_bytes(self._read(2), "big")
            elif n == 127:
                n = int.from_bytes(self._read(8), "big")
            if b1 & 0x80:
                self._read(4)
            payload = self._read(n)
            if opcode == 0x9:
                self._send(0xA, payload)
                continue
            if opcode == 0x8:
                return
            if opcode in (0x1, 0x0):
                message += payload
                if b0 & 0x80:
                    try:
                        yield json.loads(message)
                    except ValueError:
                        pass
                    message = b""


def mmctl(*args):
    return subprocess.run(["docker", "exec", CONTAINER, "/mattermost/bin/mmctl", "--local", *args],
                          capture_output=True, text=True)


def setup(a):
    if mmctl("user", "search", BOT).stdout.find(BOT) < 0:
        # `bot create` needs an owner session, so: sign the user up through the API (the dev server is open; the
        # throwaway password travels in the request body, not in any process's arguments), then convert it.
        req = urllib.request.Request(a.base + "/api/v4/users", method="POST", headers={"Content-Type": "application/json"},
                                     data=json.dumps({"username": BOT, "email": BOT + "@relay.invalid",
                                                      "password": secrets.token_urlsafe(24) + "aA1!"}).encode())
        try:
            urllib.request.urlopen(req, timeout=30).close()
        except urllib.error.HTTPError as e:
            raise SystemExit(f"sign-up: {e.code} (needs TeamSettings.EnableOpenServer on the dev server)")
        r = mmctl("user", "convert", BOT, "--bot")
        if r.returncode:
            raise SystemExit("convert to bot: " + r.stderr.strip())
        mmctl("bot", "update", BOT, "--display-name", "Approval Demo")
    r = mmctl("token", "generate", BOT, "relay-post-actions-smoke", "--json")
    if r.returncode:
        raise SystemExit("token generate: " + r.stderr.strip())
    out = json.loads(r.stdout)
    token = (out[0] if isinstance(out, list) else out)["token"]
    path = os.path.expanduser(a.bot_token_file)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(token)
    print(f"{BOT}: token written to {path}")


def resolve_channel(a, token, me):
    if a.channel.startswith("dm:"):
        status, user = http(a.base, token, "GET", "/users/username/" + a.channel[3:])
        if status != 200:
            raise SystemExit(f"user {a.channel[3:]}: {status} {user.get('message')}")
        status, channel = http(a.base, token, "POST", "/channels/direct", [me, user["id"]])
        if status not in (200, 201):
            raise SystemExit(f"DM: {status} {channel.get('message')}")
        return channel["id"]
    return a.channel


def post_example(a, token, channel, kind, root=""):
    """Posts one example; returns (post, card key or None)."""
    body = {"channel_id": channel, "root_id": root, "props": {"disable_mentions": True}}
    key = None
    if kind == "text":
        body["message"] = TEXT_PROMPT
    else:
        key = secrets.token_hex(16)
        body["message"] = CARD_TEXT
        body["props"]["attachments"] = [{"actions": [
            {"id": choice, "name": name, "type": "button", "style": "danger" if choice == "deny" else "good",
             "integration": {"url": f"/plugins/{PLUGIN}/v1/exec-approval", "context": {"card": key, "choice": choice}}}
            for name, choice in (("Allow Once", "once"), ("Deny", "deny"))]}]
    status, post = http(a.base, token, "POST", "/posts", body)
    if status != 201:
        raise SystemExit(f"post: {status} {post.get('message')}")
    return post, key


class Hermes:
    """Hermes's part: resolves cards from the plugin's event, answers typed commands after a text prompt."""

    def __init__(self, a, token, me):
        self.a, self.token, self.me = a, token, me
        self.cards = {}    # card key → post
        self.prompts = {}  # (channel, root) → prompt post id, open text prompts
        self.log = []      # what happened, for --server-check
        self.lock = threading.Lock()

    def note(self, what, **data):
        entry = {"t": round(time.time(), 3), "what": what, **data}
        with self.lock:
            self.log.append(entry)
        print(json.dumps(entry, ensure_ascii=False), flush=True)

    def track_card(self, post, key):
        self.cards[key] = post

    def track_prompt(self, post):
        self.prompts[(post["channel_id"], post.get("root_id", ""))] = post["id"]

    def handle(self, event):
        name = event.get("event")
        data = event.get("data") or {}
        if name == EVENT:
            card = self.cards.get(data.get("card"))
            ok = bool(card) and (data.get("post_id"), data.get("channel_id"), data.get("root_id")) == (
                card["id"], card["channel_id"], card.get("root_id", "")) and data.get("choice") in RESOLVED
            self.note("plugin event", ok=ok, choice=data.get("choice"), post_id=data.get("post_id"),
                      channel_type=data.get("channel_type"), user_id=data.get("user_id"))
            if not ok:
                return
            del self.cards[data["card"]]
            status, _ = http(self.a.base, self.token, "PUT", f"/posts/{card['id']}/patch",
                             {"props": {"attachments": [{"text": RESOLVED[data['choice']]}], "disable_mentions": True}})
            self.note("card patched", status=status, post_id=card["id"], text=RESOLVED[data["choice"]])
            self.follow_up(card["channel_id"], card.get("root_id", ""), "once" if data["choice"] == "once" else "deny")
        elif name == "posted":
            try:
                post = json.loads(data.get("post") or "{}")
            except ValueError:
                return
            if post.get("user_id") == self.me:
                return
            text = (post.get("message") or "").strip()
            m = re.fullmatch(r"[/!](approve(?: session| always)?|deny)", text)
            key = (post.get("channel_id"), post.get("root_id", ""))
            if not m or key not in self.prompts:
                return
            prompt = self.prompts.pop(key)
            self.note("typed answer", command=text, post_id=post.get("id"), prompt=prompt, root_id=key[1])
            status, _ = http(self.a.base, self.token, "POST", "/posts",
                             {"channel_id": key[0], "root_id": key[1], "message": TEXT_ANSWERS[m.group(1)]})
            self.note("bot answered", status=status, text=TEXT_ANSWERS[m.group(1)])
            self.follow_up(key[0], key[1], "deny" if m.group(1) == "deny" else "once", answered=True)

    def follow_up(self, channel, root, choice, answered=False):
        # The agent continues after an approval (the command's output) and stops after a denial.
        if choice == "deny":
            return
        status, _ = http(self.a.base, self.token, "POST", "/posts", {
            "channel_id": channel, "root_id": root,
            "message": "Done: `" + COMMAND + "` finished (exit 0). The demo directory is gone."})
        self.note("bot continued", status=status)

    def serve(self, until):
        ws = WebSocket(self.a.base, self.token)
        for event in ws.events(until):
            self.handle(event)


def check(a, token, me):
    person = read_token(a.person_session_file)
    status, person_user = http(a.base, person, "GET", "/users/me")
    if status != 200:
        raise SystemExit("person session: " + str(status))
    a.channel = "dm:" + person_user["username"]
    channel = resolve_channel(a, token, me)
    hermes = Hermes(a, token, me)
    t = threading.Thread(target=hermes.serve, args=(time.monotonic() + 60,), daemon=True)
    t.start()
    time.sleep(1.5)
    checks = []

    def wait(pred, seconds=10):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            with hermes.lock:
                if any(pred(e) for e in hermes.log):
                    return True
            time.sleep(0.2)
        return False

    for where, root_kind in (("DM", None), ("thread", "root")):
        root = ""
        if root_kind:
            status, top = http(a.base, person, "POST", "/posts", {"channel_id": channel, "message": "smoke: thread root for approvals"})
            root = top["id"]
        # The card: Allow Once, then a second card denied.
        for choice in ("once", "deny"):
            card, key = post_example(a, token, channel, "card", root)
            hermes.track_card(card, key)
            status, body = http(a.base, person, "POST", f"/posts/{card['id']}/actions/{choice}", {})
            checks.append((f"{where}: card {choice} → server accepted the action ({status})", status == 200))
            checks.append((f"{where}: card {choice} → plugin event reached the bot",
                           wait(lambda e: e["what"] == "plugin event" and e.get("post_id") == card["id"] and e.get("ok"))))
            ok = False
            for _ in range(50):
                status, updated = http(a.base, person, "GET", f"/posts/{card['id']}")
                attachments = (updated.get("props") or {}).get("attachments") or []
                if attachments and attachments[0].get("text") == RESOLVED[choice] and not attachments[0].get("actions"):
                    ok = True
                    break
                time.sleep(0.2)
            checks.append((f"{where}: card {choice} → post updated to '{RESOLVED[choice]}' without buttons", ok))
        # A stale tap on the resolved card is refused by the server (the action is gone).
        status, _ = http(a.base, person, "POST", f"/posts/{card['id']}/actions/once", {})
        checks.append((f"{where}: tap on a resolved card refused ({status})", status >= 400))
        # The typed prompt: answered as Relay's button does (the command in the prompt's thread).
        prompt, _ = post_example(a, token, channel, "text", root)
        hermes.track_prompt(prompt)
        status, answer = http(a.base, person, "POST", "/posts", {"channel_id": channel, "root_id": root, "message": "/approve always"})
        checks.append((f"{where}: typed '/approve always' posted in the prompt's thread ({status})", status == 201))
        checks.append((f"{where}: the bot saw the typed answer for its prompt",
                       wait(lambda e: e["what"] == "typed answer" and e.get("prompt") == prompt["id"])))
    report = {"mode": "post-actions", "channel": channel, "checks": [{"check": c, "ok": ok} for c, ok in checks]}
    if a.out:
        with open(os.path.join(a.out, "post-actions-server-check.json"), "w") as f:
            json.dump({**report, "log": hermes.log}, f, ensure_ascii=False, indent=1)
    print(json.dumps(report, ensure_ascii=False, indent=1))
    return all(ok for _, ok in checks)


def prompt_choices(message):
    """The typed approval commands a message names (a loose mirror of AgentApprovalPrompt.parse)."""
    if "```" not in message:
        return []
    outside = re.sub(r"```.*?```", "", message, flags=re.S)
    return [c for c in re.findall(r"`([/!](?:approve(?: session| always)?|deny))`", outside)]


def ask_bot(a):
    person = read_token(a.person_session_file)
    status, bot = http(a.base, person, "GET", "/users/username/" + a.bot)
    status, me = http(a.base, person, "GET", "/users/me")
    status, channel = http(a.base, person, "POST", "/channels/direct", [me["id"], bot["id"]])
    status, asked = http(a.base, person, "POST", "/posts", {"channel_id": channel["id"], "message": a.ask_bot})
    if status != 201:
        raise SystemExit(f"ask: {status} {asked.get('message')}")
    print(json.dumps({"asked": asked["id"], "channel_id": channel["id"]}), flush=True)
    since = asked["create_at"]
    end = time.monotonic() + a.wait_seconds
    seen = set()
    while time.monotonic() < end:
        status, page = http(a.base, person, "GET", f"/channels/{channel['id']}/posts?since={since}")
        for post in sorted((page.get("posts") or {}).values(), key=lambda p: p["create_at"]):
            if post["id"] in seen or post["user_id"] != bot["id"]:
                continue
            seen.add(post["id"])
            choices = prompt_choices(post.get("message", ""))
            print(json.dumps({"bot_post": post["id"], "root_id": post.get("root_id", ""), "choices": choices,
                              "has_attachments": bool((post.get("props") or {}).get("attachments")),
                              "message": post.get("message", "")[:400]}, ensure_ascii=False), flush=True)
            if choices:
                return post
        time.sleep(1.5)
    raise SystemExit("no approval prompt within --wait-seconds")


def watch(a):
    person = read_token(a.person_session_file)
    status, post = http(a.base, person, "GET", "/posts/" + a.watch)
    since = post["create_at"]
    end = time.monotonic() + a.watch_seconds
    seen = {post["id"]}
    while time.monotonic() < end:
        status, page = http(a.base, person, "GET", f"/channels/{post['channel_id']}/posts?since={since}")
        for item in sorted((page.get("posts") or {}).values(), key=lambda p: p["create_at"]):
            if item["id"] in seen or item.get("root_id", "") != post.get("root_id", "") or item.get("delete_at"):
                continue
            seen.add(item["id"])
            print(json.dumps({"post": item["id"], "user_id": item["user_id"], "message": item.get("message", "")[:400]},
                             ensure_ascii=False), flush=True)
        time.sleep(1.5)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", default="http://127.0.0.1:8065")
    ap.add_argument("--bot-token-file", default=os.environ.get("RELAY_ACTIONS_BOT_TOKEN_FILE", "~/.config/relay-post-actions/demo-bot.token"))
    ap.add_argument("--person-session-file", default=os.environ.get("RELAY_PERSON_SESSION_FILE"))
    ap.add_argument("--channel", default="dm:carol", help="dm:<username> or a channel id")
    ap.add_argument("--root", default="", help="--post: a thread root post id")
    ap.add_argument("--setup", action="store_true")
    ap.add_argument("--post", choices=("text", "card"))
    ap.add_argument("--serve", action="store_true")
    ap.add_argument("--serve-seconds", type=int, default=0)
    ap.add_argument("--server-check", action="store_true", help="the server path only (plugin event, patch, typed answers); the client guards are unit-tested")
    ap.add_argument("--out", default="")
    ap.add_argument("--ask-bot", help="text the person sends to a real agent's DM")
    ap.add_argument("--bot", default="agent-browser", help="--ask-bot: the agent's username")
    ap.add_argument("--wait-seconds", type=int, default=240)
    ap.add_argument("--watch", help="a post id: print what follows it")
    ap.add_argument("--watch-seconds", type=int, default=120)
    a = ap.parse_args()
    if a.ask_bot or a.watch:
        if not a.person_session_file:
            raise SystemExit("--ask-bot and --watch need --person-session-file")
        if a.ask_bot:
            ask_bot(a)
        else:
            watch(a)
        return
    if a.setup:
        os.makedirs(os.path.dirname(os.path.expanduser(a.bot_token_file)), exist_ok=True)
        setup(a)
        return
    token = read_token(a.bot_token_file)
    status, me = http(a.base, token, "GET", "/users/me")
    if status != 200:
        raise SystemExit(f"bot token: {status}")
    if a.server_check:
        if not a.person_session_file:
            raise SystemExit("--server-check needs --person-session-file")
        sys.exit(0 if check(a, token, me["id"]) else 1)
    hermes = Hermes(a, token, me["id"])
    state_path = os.path.expanduser(os.path.join(os.path.dirname(a.bot_token_file), "open-examples.json"))
    if a.post:
        channel = resolve_channel(a, token, me["id"])
        post, key = post_example(a, token, channel, a.post, a.root)
        state = {"cards": {}, "prompts": []}
        if os.path.exists(state_path):
            with open(state_path) as f:
                state = json.load(f)
        if key:
            state["cards"][key] = {k: post[k] for k in ("id", "channel_id", "root_id")}
        else:
            state["prompts"].append({k: post[k] for k in ("id", "channel_id", "root_id")})
        with open(state_path, "w") as f:
            json.dump(state, f)
        print(json.dumps({"posted": a.post, "post_id": post["id"], "channel_id": channel, "root_id": post.get("root_id", "")}))
    if a.serve:
        if os.path.exists(state_path):
            with open(state_path) as f:
                state = json.load(f)
            for key, post in state["cards"].items():
                hermes.track_card(post, key)
            for post in state["prompts"]:
                hermes.track_prompt(post)
        until = time.monotonic() + (a.serve_seconds or 10 ** 9)
        while time.monotonic() < until:
            try:
                hermes.serve(until)
            except (EOFError, OSError) as e:
                print(f"websocket: {e}; reconnecting", file=sys.stderr)
                time.sleep(2)


if __name__ == "__main__":
    main()
