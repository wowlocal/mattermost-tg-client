#!/usr/bin/env python3
"""Thread follow smoke (docs/relay-thread-follow.md, "Verification"): a person's post to a bot that answers in its
thread opens the thread, the bot's work shows while it answers, and the indicators clear with the answer.

The bot is scripted here and speaks Hermes on the wire (gateway/platforms/base.py `_keep_typing`, the Mattermost
adapter's `send_typing`, `run_turn_progress`): a typing event every 2 s with only `channel_id`, one progress post
edited as tools run ("📖 client_browser_page_text...", then "🐍 Running code"), then the answer; in thread mode every
post has `root_id` = the person's post, in flat mode none. Use a bot no Hermes worker serves (the tgw-smoke bot).
The person's posts go through Relay's composer with real touches (AXe), so the send path is the app's own.

    tools/relay_thread_follow_smoke.py --udid <sim> --axe <AXe> --bot-token-file <file> --out <dir> \
        [--base http://127.0.0.1:8065] [--person carol] [--cases flat,first,known,away,flatanswer]

  flat        the bot answers flat: Relay stays in the DM (its title says "working"); the style is learned as flat
  first       the bot answers in its thread for the first time: the thread opens on its first reply
  known       a bot known to answer in threads: the thread opens right after Send, before the bot's first post;
              "<bot> is working" in the thread's title; the answer arrives; the indicator clears
  away        the person goes back to the DM mid-turn: the post's button reads "<bot> is replying…", then "N Replies"
  flatanswer  the thread is open and the bot answers in the DM: "<bot> replied in the chat"

Screenshots of each step go to --out with index.json; the checks to checks.json. Exit status 1 when a check fails.

--serve thread|flat plays the bot only, for any client (Relay Android on an emulator, by hand or with adb): it answers
each new top-level post the person makes in the bot's DM, as above, until --serve-for seconds pass (--udid and --axe
are not needed then):

    tools/relay_thread_follow_smoke.py --serve thread --bot-token-file <file> --person bob --serve-for 600
    tools/relay_thread_follow_smoke.py --preflight --bot-token-file <file> --person carol   # read-only checks
"""
import argparse
import json
import os
import subprocess
import sys
import threading
import time
import urllib.request

TOOLS = os.path.dirname(os.path.abspath(__file__))


def http(base, token, method, path, body=None, timeout=20):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(base + "/api/v4" + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read()
        return json.loads(raw) if raw else {}


class ScriptedAgent:
    """One bot turn as Hermes runs it."""

    def __init__(self, base, token, bot_id, channel):
        self.base, self.token, self.bot_id, self.channel = base, token, bot_id, channel

    def typing_loop(self, stop):
        while not stop.is_set():
            try:
                http(self.base, self.token, "POST", f"/users/{self.bot_id}/typing", {"channel_id": self.channel})
            except Exception as e:  # noqa: BLE001 - a missed tick is fine
                print("  typing:", e)
            stop.wait(2.0)

    def post(self, message, root):
        body = {"channel_id": self.channel, "message": message, "props": {"disable_mentions": True}}
        if root:
            body["root_id"] = root
        return http(self.base, self.token, "POST", "/posts", body)["id"]

    def turn(self, root_post, thread, progress_at=1.5, edit_at=4.0, answer_at=9.0, answer="Here you go: 3 flights, the cheapest is €89."):
        """Runs a turn for the person's post `root_post` (in a thread when `thread`); returns the posts' ids."""
        root = root_post if thread else ""
        stop = threading.Event()
        started = time.time()
        typing = threading.Thread(target=self.typing_loop, args=(stop,), daemon=True)
        time.sleep(0.4)
        typing.start()
        out = {}

        def at(t):
            time.sleep(max(0.0, started + t - time.time()))
        at(progress_at)
        out["progress"] = self.post("📖 client_browser_page_text...", root)
        at(edit_at)
        http(self.base, self.token, "PUT", f"/posts/{out['progress']}/patch", {"message": "📖 client_browser_page_text...\n🐍 Running code import re"})
        at(answer_at)
        out["answer"] = self.post(answer, root)
        stop.set()
        typing.join(3)
        return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid")
    ap.add_argument("--axe")
    ap.add_argument("--serve", choices=["thread", "flat"], help="play the bot only: answer the person's new posts")
    ap.add_argument("--serve-for", type=int, default=600, help="--serve: seconds")
    ap.add_argument("--preflight", action="store_true", help="read-only: the bot, the person, their DM, CRT")
    ap.add_argument("--bot-token-file", required=True, help="a bot no Hermes worker serves (never printed)")
    ap.add_argument("--person-session-file", help="the person's session token, to read their posts (default: the bot reads the DM)")
    ap.add_argument("--base", default="http://127.0.0.1:8065")
    ap.add_argument("--person", default="carol")
    ap.add_argument("--out", default=".")
    ap.add_argument("--cases", default="flat,first,known,away,flatanswer")
    a = ap.parse_args()
    if not (a.serve or a.preflight) and not (a.udid and a.axe):
        ap.error("the cases need --udid and --axe (--serve and --preflight don't)")
    os.makedirs(a.out, exist_ok=True)
    token = open(os.path.expanduser(a.bot_token_file)).read().strip()
    bot = http(a.base, token, "GET", "/users/me")
    person = http(a.base, token, "GET", f"/users/username/{a.person}")
    if a.preflight:
        config = http(a.base, token, "GET", "/config/client?format=old")
        print(json.dumps({"bot": bot["username"], "bot_is_bot": bot.get("is_bot"), "person": person["username"],
                          "collapsed_threads": config.get("CollapsedThreads"), "server": config.get("Version")}))
        ok = bot.get("is_bot") and config.get("CollapsedThreads") in ("default_on", "always_on")
        sys.exit(0 if ok else 1)
    channel = http(a.base, token, "POST", "/channels/direct", [bot["id"], person["id"]])["id"]
    agent = ScriptedAgent(a.base, token, bot["id"], channel)
    if a.serve:
        return serve(a, token, person, channel, agent)
    env = dict(os.environ, AXE=a.axe)
    shots, checks = [], []

    def remote(*args):
        out = subprocess.run([sys.executable, os.path.join(TOOLS, "relay-remote.py"), a.udid, *args], capture_output=True, text=True)
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {}
        return result.get("extra", {}) if result.get("ok") else {"error": result.get("error")}

    def axe(*args):
        return subprocess.run([sys.executable, os.path.join(TOOLS, "relay-axe.py"), a.udid, *[str(x) for x in args]], capture_output=True, text=True, env=env)

    def shot(name, what):
        path = os.path.join(a.out, name)
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", path], capture_output=True)
        shots.append({"file": name, "what": what, "when": time.strftime("%Y-%m-%dT%H:%M:%S")})
        print("  screenshot:", name, "-", what)

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": detail})
        print(("  PASS " if ok else "  FAIL ") + name + (f" ({detail})" if detail else ""))

    def screen_text():
        return axe("ocr").stdout.lower()

    def wait_text(text, timeout=10.0):
        end = time.time() + timeout
        while time.time() < end:
            if text.lower() in screen_text():
                return True
            time.sleep(0.4)
        return False

    def thread_id():
        return remote("visible").get("threadId", 0)

    def wait_thread(timeout):
        end = time.time() + timeout
        while time.time() < end:
            t = thread_id()
            if t:
                return t
            time.sleep(0.25)
        return 0

    def open_dm():
        for _ in range(4):
            remote("back")
        remote("chat", "query=dm:" + bot["username"])
        time.sleep(1.5)

    def send(text):
        """Types `text` in the composer and taps Send; returns the person's post id and the time of the tap."""
        since = int(time.time() * 1000) - 2000
        if axe("tap", "Message", "--exact").returncode != 0:
            axe("tap-xy", 200, 826)
        time.sleep(0.6)
        axe("type", text)
        time.sleep(0.4)
        if axe("tap", "Send", "--exact").returncode != 0:
            axe("tap-xy", 353, 826)
        tapped = time.time()
        end = time.time() + 15
        while time.time() < end:
            posts = http(a.base, token, "GET", f"/channels/{channel}/posts?since={since}")
            for pid in posts.get("order", []):
                p = posts["posts"][pid]
                # The keyboard capitalizes the first letter and may split words ("flat answer").
                if p["user_id"] == person["id"] and not p["root_id"] and "".join(p["message"].lower().split()) == "".join(text.lower().split()):
                    return pid, tapped
            time.sleep(0.2)
        raise SystemExit(f"the person's post did not reach the server: {text!r}")

    stamp = str(int(time.time()) % 100000)
    cases = [c.strip() for c in a.cases.split(",") if c.strip()]
    name = bot.get("first_name") or bot["username"]

    if "flat" in cases:
        print("\n== flat: the bot answers in the DM")
        open_dm()
        root, _ = send(f"tf flat {stamp}")
        check("flat: the post reached the server", root)
        turn = background(lambda: agent.turn(root, thread=False))
        time.sleep(2.5)
        shot("01-flat-working.png", "flat bot: the DM, its title says working")
        check("flat: stays in the DM while the bot works", thread_id() == 0)
        turn.join(20)
        time.sleep(1.5)
        shot("02-flat-answered.png", "flat bot: the answer in the DM")
        check("flat: still in the DM after the answer", thread_id() == 0)
        # "flat" is committed when the turn ends that way: 30 s without a thread reply after the answer.
        time.sleep(32)

    if "first" in cases:
        print("\n== first: the bot answers in its thread for the first time")
        open_dm()
        root, tapped = send(f"tf first {stamp}")
        time.sleep(1.2)
        check("first: no open before the bot's first reply (style flat or unknown)", thread_id() == 0)
        turn = background(lambda: agent.turn(root, thread=True, progress_at=2.0))
        opened = wait_thread(8)
        check("first: the thread opens on the bot's first reply", opened, f"{time.time() - tapped:.1f} s after Send")
        time.sleep(0.8)
        shot("03-first-opened.png", "first thread reply: the thread opened, the progress post, working")
        turn.join(20)
        time.sleep(1.5)
        shot("04-first-answered.png", "first thread reply: the answer in the thread")

    if "known" in cases:
        print("\n== known: the thread opens right after Send")
        open_dm()
        root, tapped = send(f"tf known {stamp}")
        turn = background(lambda: agent.turn(root, thread=True, progress_at=4.0, edit_at=6.0, answer_at=11.0))
        opened = wait_thread(3)
        delay = time.time() - tapped
        check("known: the thread opens before the bot's first post", opened and delay < 4.0, f"{delay:.1f} s after Send")
        working = wait_text("is working", 4)
        shot("05-known-opened-working.png", "known thread bot: the thread right after Send, '<bot> is working' in the title")
        check("known: '<bot> is working' in the thread's title", working)
        time.sleep(3.5)
        shot("06-known-progress.png", "known thread bot: the progress post in the thread, still working")
        turn.join(20)
        time.sleep(2.0)
        shot("07-known-answered.png", "known thread bot: the answer; the title no longer says working")
        cleared = not wait_text("is working", 9)
        check("known: the indicator clears after the answer", cleared)

    if "away" in cases:
        print("\n== away: back to the DM mid-turn")
        open_dm()
        root, tapped = send(f"tf away {stamp}")
        turn = background(lambda: agent.turn(root, thread=True, progress_at=2.0, edit_at=5.0, answer_at=12.0))
        wait_thread(3)
        time.sleep(1.0)
        remote("back")
        time.sleep(1.5)
        replying = wait_text("is replying", 5)
        shot("08-away-replying.png", "back in the DM mid-turn: the post's button reads '<bot> is replying…'")
        check("away: the post's button reads '<bot> is replying…'", replying)
        check("away: no second open while the person is in the DM", thread_id() == 0)
        turn.join(25)
        time.sleep(2.5)
        shot("09-away-answered.png", "back in the DM: the answer arrived, the button reads 'N Replies'")
        check("away: the button is back to 'N Replies'", wait_text("replies", 5) and not wait_text("is replying", 1))

    if "flatanswer" in cases:
        print("\n== flatanswer: the bot answers in the DM while its thread is open")
        open_dm()
        root, tapped = send(f"tf flatanswer {stamp}")
        turn = background(lambda: agent.turn(root, thread=False, progress_at=3.0, answer_at=6.0))
        opened = wait_thread(3)
        check("flatanswer: the thread opened after Send", opened)
        turn.join(20)
        toast = wait_text("replied in the chat", 5)
        shot("10-flatanswer-toast.png", "thread open, the bot answered in the DM: '<bot> replied in the chat'")
        check("flatanswer: '<bot> replied in the chat'", toast)

    with open(os.path.join(a.out, "index.json"), "w") as f:
        json.dump(shots, f, indent=1)
    with open(os.path.join(a.out, "checks.json"), "w") as f:
        json.dump(checks, f, indent=1)
    failed = [c for c in checks if not c["ok"]]
    print(f"\n{len(checks) - len(failed)}/{len(checks)} checks passed; screenshots in {a.out}")
    sys.exit(1 if failed else 0)


def serve(a, token, person, channel, agent):
    """Answers each new top-level post of the person in the DM (one turn at a time), for --serve-for seconds."""
    since = int(time.time() * 1000)
    seen = set()
    end = time.time() + a.serve_for
    print(f"serving {a.serve} turns in the DM with {a.person} for {a.serve_for} s")
    while time.time() < end:
        try:
            posts = http(a.base, token, "GET", f"/channels/{channel}/posts?since={since}")
        except Exception as e:  # noqa: BLE001 - keep serving
            print("  poll:", e)
            time.sleep(1)
            continue
        roots = sorted((p for p in posts.get("posts", {}).values()
                        if p["user_id"] == person["id"] and not p["root_id"] and not p.get("type") and p["id"] not in seen
                        and not p["message"].startswith("/")), key=lambda p: p["create_at"])
        for p in roots:
            seen.add(p["id"])
            print(f"  turn on {p['id']} ({p['message'][:40]!r}), {a.serve}")
            print("   ", agent.turn(p["id"], thread=(a.serve == "thread")))
        time.sleep(0.3)


def background(fn):
    box = {}
    thread = threading.Thread(target=lambda: box.setdefault("value", fn()), daemon=True)
    thread.start()

    class Handle:
        def join(self, timeout=None):
            thread.join(timeout)
            return box.get("value")
    return Handle()


if __name__ == "__main__":
    main()
