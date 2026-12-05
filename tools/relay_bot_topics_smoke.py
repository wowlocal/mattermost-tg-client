#!/usr/bin/env python3
"""Bot topics smoke (docs/relay-bot-topics.md, "Verification"): a scripted bot that answers in threads, as Hermes does
in thread mode, and names each new topic through the org.relaychat.browser server plugin (PUT /v2/topics/{root}),
as our Hermes plugin does. Use a bot no Hermes worker serves (the tgw-smoke bot). Tokens are read from files and
never printed.

    # play the bot: every new post of the person in the bot's DM gets a turn in its thread (typing every 2 s, a
    # progress post edited as tools run, the answer); a new topic gets the title "<first words>" after the answer
    tools/relay_bot_topics_smoke.py serve --bot-token-file <file> --person carol [--serve-for 900] [--answer-at 9]

    # old history for the "existing history" case: two threads and a flat post, written through the API
    tools/relay_bot_topics_smoke.py seed --bot-token-file <file> --person-token-file <file> --person carol

    # a flat bot post (a notification: no thread)
    tools/relay_bot_topics_smoke.py flat --bot-token-file <file> --person carol --message "Mac Status: all good"

    # read-only: the DM's threads and their stored titles
    tools/relay_bot_topics_smoke.py titles --bot-token-file <file> --person carol

    # Relay iOS on a simulator (debug build: the debug remote and AXe drive the app; the scripted bot plays inside):
    # new topic, second topic, switching back, per-topic unread, the chat list row, other chats; screenshots + checks
    tools/relay_bot_topics_smoke.py ios --udid <sim> --axe <AXe> --bot-token-file <file> --person carol --out <dir> \
        [--force] [--other-bot agent-browser] [--human bob]

The person's own posts come from the app under test (Relay iOS on a simulator, Relay Android on an emulator).
"""
import argparse
import json
import os
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from relay_thread_follow_smoke import ScriptedAgent, http  # noqa: E402

PLUGIN = "/plugins/org.relaychat.browser"


def plugin(base, token, method, path, body=None):
    """A request to the server plugin (not under /api/v4)."""
    import urllib.request
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(base + PLUGIN + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json",
                                          "X-Requested-With": "XMLHttpRequest"})
    with urllib.request.urlopen(req, timeout=20) as r:
        raw = r.read()
        return json.loads(raw) if raw else {}


def title_for(message):
    """The scripted bot's title: the message's first four words, capitalized (a stand-in for the model's)."""
    words = [w.strip(".,!?:;") for w in message.split()][:4]
    title = " ".join(w for w in words if w)
    return (title[:1].upper() + title[1:])[:40] or "New topic"


def setup(a):
    token = open(os.path.expanduser(a.bot_token_file)).read().strip()
    bot = http(a.base, token, "GET", "/users/me")
    person = http(a.base, token, "GET", f"/users/username/{a.person}")
    channel = http(a.base, token, "POST", "/channels/direct", [bot["id"], person["id"]])["id"]
    return token, bot, person, channel


def serve(a):
    token, bot, person, channel = setup(a)
    agent = ScriptedAgent(a.base, token, bot["id"], channel)
    since = int(time.time() * 1000)
    seen = set()
    end = time.time() + a.serve_for
    log = []
    print(f"serving topics in the DM with {a.person} for {a.serve_for} s (channel {channel})", flush=True)

    def turn(post):
        root = post.get("root_id") or post["id"]
        is_new_topic = not post.get("root_id")
        text = post.get("message", "")
        answer = f"Answer to “{text[:60]}”: done. (topic {root[:6]})"
        started = time.time()
        out = agent.turn(root, True, progress_at=a.progress_at, edit_at=a.progress_at + 2.5, answer_at=a.answer_at,
                         answer=answer)
        entry = {"post": post["id"], "root": root, "new_topic": is_new_topic, "answer": out.get("answer"),
                 "answer_after_s": round(time.time() - started, 1)}
        if is_new_topic and not a.no_titles:
            title = title_for(text)
            try:
                plugin(a.base, token, "PUT", f"/v2/topics/{root}", {"title": title})
                entry["title"] = title
            except Exception as e:  # noqa: BLE001 - the smoke reports it
                entry["title_error"] = str(e)
        log.append(entry)
        print(json.dumps(entry, ensure_ascii=False), flush=True)

    while time.time() < end:
        try:
            posts = http(a.base, token, "GET", f"/channels/{channel}/posts?since={since}")
        except Exception as e:  # noqa: BLE001 - keep serving
            print("  poll:", e, flush=True)
            time.sleep(1)
            continue
        for pid in posts.get("order", [])[::-1]:
            p = posts["posts"][pid]
            if pid in seen or p.get("user_id") != person["id"] or p.get("type") or p.get("delete_at"):
                continue
            if p.get("create_at", 0) < since:
                continue
            seen.add(pid)
            if (p.get("message") or "").startswith("/"):
                continue
            threading.Thread(target=turn, args=(p,), daemon=True).start()
        time.sleep(0.7)
    if a.log:
        with open(a.log, "w") as f:
            json.dump(log, f, ensure_ascii=False, indent=1)


def seed(a):
    token, bot, person, channel = setup(a)
    ptoken = open(os.path.expanduser(a.person_token_file)).read().strip()
    agent = ScriptedAgent(a.base, token, bot["id"], channel)

    def own(message, root=""):
        body = {"channel_id": channel, "message": message}
        if root:
            body["root_id"] = root
        return http(a.base, ptoken, "POST", "/posts", body)["id"]
    made = []
    for question, answers in ((a.prefix + "Compare flights to Lisbon", ["Two options: TAP at 9:10, easyJet at 13:40."]),
                              (a.prefix + "Summarize the release notes", ["Three changes: topics, titles, unread."])):
        root = own(question)
        for answer in answers:
            agent.post(answer, root)
        made.append(root)
        time.sleep(1.2)
    own("And the cheaper one?", made[0])
    agent.post("easyJet, €64.", made[0])
    flat = agent.post(a.prefix + "Daily digest: nothing new.", "")
    print(json.dumps({"channel": channel, "threads": made, "flat": flat}))


def flat(a):
    token, bot, person, channel = setup(a)
    agent = ScriptedAgent(a.base, token, bot["id"], channel)
    print(json.dumps({"flat": agent.post(a.message, "")}))


def titles(a):
    token, bot, person, channel = setup(a)
    stored = plugin(a.base, token, "GET", f"/v2/topics?channel_id={channel}").get("titles", {})
    roots = http(a.base, token, "GET", f"/channels/{channel}/posts?per_page=100")
    rows = []
    for pid in roots.get("order", []):
        p = roots["posts"][pid]
        if p.get("root_id"):
            continue
        rows.append({"root": pid, "by": "person" if p["user_id"] == person["id"] else "bot",
                     "message": p.get("message", "")[:50], "replies": p.get("reply_count", 0), "title": stored.get(pid)})
    print(json.dumps({"channel": channel, "roots": rows}, ensure_ascii=False, indent=1))


def ios(a):
    """The iOS cases (docs/relay-bot-topics.md, "Verification")."""
    import subprocess
    token, bot, person, channel = setup(a)
    agent = ScriptedAgent(a.base, token, bot["id"], channel)
    os.makedirs(a.out, exist_ok=True)
    tools = os.path.dirname(os.path.abspath(__file__))
    env = dict(os.environ, AXE=a.axe)
    shots, checks = [], []

    def remote(*args):
        out = subprocess.run([sys.executable, os.path.join(tools, "relay-remote.py"), a.udid, *args], capture_output=True, text=True)
        try:
            result = json.loads(out.stdout)
        except ValueError:
            return {"error": out.stdout[-300:] + out.stderr[-300:]}
        return result.get("extra", {}) if result.get("ok") else {"error": result.get("error"), **(result.get("extra") or {})}

    def axe(*args):
        return subprocess.run([sys.executable, os.path.join(tools, "relay-axe.py"), a.udid, *[str(x) for x in args]], capture_output=True, text=True, env=env)

    def shot(name, what):
        subprocess.run(["xcrun", "simctl", "io", a.udid, "screenshot", os.path.join(a.out, name)], capture_output=True)
        shots.append({"file": name, "what": what, "when": time.strftime("%Y-%m-%dT%H:%M:%S")})
        print("  screenshot:", name, "-", what, flush=True)

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": detail})
        print(("  PASS " if ok else "  FAIL ") + name + (f" ({detail})" if detail else ""), flush=True)

    def location():
        return remote("visible").get("location", -1)

    def forum_state():
        state = remote("bot-topics-state")
        for chat in state.get("forums", []):
            if chat.get("channel") == channel:
                return chat
        return None

    def topic(root_post):
        chat = forum_state() or {}
        return next((t for t in chat.get("topics", []) if t.get("root") == root_post), None)

    def wait(f, timeout, step=0.3):
        end = time.time() + timeout
        while time.time() < end:
            value = f()
            if value:
                return value
            time.sleep(step)
        return None

    def open_dm(username):
        for _ in range(4):
            remote("back")
        remote("chat", "query=dm:" + username)
        time.sleep(1.5)

    def send(text):
        since = int(time.time() * 1000) - 2000
        # Found by the labelled buttons around it (no fixed coordinates: any device size): the text field lies between
        # "Send media" and "Stickers" on their row.
        def frame(label):
            import re
            out = axe("find", label, "--exact").stdout
            m = re.search(r"@(-?\d+),(-?\d+) (\d+)x(\d+)", out)
            return tuple(int(v) for v in m.groups()) if m else None
        left, right = frame("Send media"), frame("Stickers")
        if not left or not right:
            raise SystemExit("no composer on screen (Send media / Stickers not found)")
        axe("tap-xy", (left[0] + left[2] + right[0]) // 2, left[1] + left[3] // 2)
        time.sleep(0.6)
        axe("type", text)
        time.sleep(0.4)
        if axe("tap", "Send", "--exact").returncode != 0:
            raise SystemExit("no Send button on screen")
        tapped = time.time()
        squash = lambda t: "".join(t.lower().split())
        def found():
            posts = http(a.base, token, "GET", f"/channels/{channel}/posts?since={since}")
            for pid in posts.get("order", []):
                p = posts["posts"][pid]
                if p["user_id"] == person["id"] and squash(p["message"]) == squash(text):
                    return p
            return None
        post = wait(found, 15, 0.2)
        if not post:
            raise SystemExit(f"the person's post did not reach the server: {text!r}")
        return post, tapped

    def background(f):
        t = threading.Thread(target=f, daemon=True)
        t.start()
        return t

    stamp = str(int(time.time()) % 100000)
    if a.force:
        remote("bot-topics", "mode=on", "bot=" + bot["username"])
    try:
        ios_cases(a, token, bot, person, channel, agent, remote, axe, shot, check, location, topic, wait, open_dm, send, background, stamp)
    finally:
        # The forced override never outlives the run (a failed check included).
        if a.force:
            remote("bot-topics", "mode=auto", "bot=" + bot["username"])
    with open(os.path.join(a.out, "checks.json"), "w") as f:
        json.dump(checks, f, indent=1)
    with open(os.path.join(a.out, "index.json"), "w") as f:
        json.dump(shots, f, indent=1)
    failed = [c for c in checks if not c["ok"]]
    print(f"\n{len(checks) - len(failed)}/{len(checks)} checks passed")
    sys.exit(1 if failed else 0)


def ios_cases(a, token, bot, person, channel, agent, remote, axe, shot, check, location, topic, wait, open_dm, send, background, stamp):
    """The cases of `ios`, in order (they build on each other)."""
    def forum_state():
        state = remote("bot-topics-state")
        for chat in state.get("forums", []):
            if chat.get("channel") == channel:
                return chat
        return None
    open_dm(bot["username"])
    state = forum_state()
    check("the bot's DM is a forum", state is not None, json.dumps({"override": remote("bot-topics-state").get("override")}))
    shot("00-forum-opened.png", "the bot's DM as its forum: the topic strip, New Chat first, old threads as topics")
    old_topics = len((state or {}).get("topics", []))
    check("existing threads show as topics", old_topics > 0, f"{old_topics} topic(s)")

    # 1. New topic from New Chat.
    remote("topic", "thread=0")
    time.sleep(0.8)
    q1 = f"Plan a trip to Rome {stamp}"
    p1, tapped = send(q1)
    check("new topic: a top-level post", not p1.get("root_id"))
    moved = wait(lambda: location() not in (0, -1, 2147483646) and location(), 6, 0.2)
    check("new topic: the chat moved into the new topic", moved, f"{time.time() - tapped:.1f} s after Send")
    t1 = wait(lambda: topic(p1["id"]), 5)
    check("new topic: a tab with the placeholder title", t1 and t1.get("title") == q1[:16], json.dumps(t1))
    shot("01-new-topic-placeholder.png", "the new topic: its tab with the 16-character placeholder")
    turn = background(lambda: (agent.turn(p1["id"], True, answer=f"Rome in May: flights from €89. ({stamp})"),
                               plugin(a.base, token, "PUT", f"/v2/topics/{p1['id']}", {"title": "Rome trip"})))
    time.sleep(2.8)
    shot("02-working.png", "the bot works: spinner on the tab, working in the title")
    turn.join(30)
    time.sleep(1.5)
    shot("03-answered-titled.png", "the answer in the topic, the tab titled by the bot")
    t1 = topic(p1["id"]) or {}
    check("new topic: the title updated", t1.get("title") == "Rome trip", t1.get("title", ""))
    vis = remote("visible")
    check("new topic: the answer is in the topic view", any("rome in may" in (m.get("text") or "").lower() for m in vis.get("messages", [])))

    # 2. A second topic.
    remote("topic", "thread=0")
    time.sleep(1.0)
    q2 = f"Summarize the release {stamp}"
    p2, _ = send(q2)
    wait(lambda: topic(p2["id"]), 6)
    t2 = topic(p2["id"])
    check("second topic: a second tab", t2 is not None and t2.get("threadId") != t1.get("threadId"))
    turn2 = background(lambda: (agent.turn(p2["id"], True, answer_at=4.0, answer=f"Release: topics, titles. ({stamp})"),
                                plugin(a.base, token, "PUT", f"/v2/topics/{p2['id']}", {"title": "Release summary"})))
    turn2.join(20)
    time.sleep(1.0)
    shot("04-second-topic.png", "two topics")

    # 3. Switch back and continue the first.
    remote("topic", f"thread={t1.get('threadId')}")
    time.sleep(1.0)
    f1, _ = send(f"And hotels {stamp}")
    check("switch back: the follow-up is a reply in the first thread", f1.get("root_id") == p1["id"], f1.get("root_id", ""))
    agent.turn(p1["id"], True, progress_at=0.5, edit_at=1.0, answer_at=2.5, answer=f"Hotels near Termini from €70. ({stamp})")
    time.sleep(1.0)
    shot("05-switched-back.png", "the first topic continued")

    # 4. Unread per topic: the bot answers in topic 1 while the person is in topic 2.
    remote("topic", f"thread={t2.get('threadId')}")
    time.sleep(1.0)
    agent.post(f"Update 1 for Rome ({stamp})", p1["id"])
    agent.post(f"Update 2 for Rome ({stamp})", p1["id"])
    unread = wait(lambda: (topic(p1["id"]) or {}).get("unread", 0) >= 2 and topic(p1["id"]), 10)
    check("unread: the first topic counts 2 unread while the person is in the second", unread, json.dumps(topic(p1["id"])))
    shot("06-unread-tab.png", "the first topic's tab with its unread count")

    # 5. Chat list row: the latest topic.
    agent.post(f"Rome: one more thing ({stamp})", p1["id"])
    for _ in range(4):
        remote("back")
    time.sleep(1.5)
    shot("07-chat-list.png", "the chat list row shows the latest topic and the DM's unread count")
    ocr = axe("ocr").stdout
    check("chat list: the row shows the latest topic's title", "Rome trip" in ocr)

    # 6. Other chats unchanged.
    if a.other_bot:
        open_dm(a.other_bot)
        time.sleep(1.0)
        shot("08-other-bot.png", f"{a.other_bot}: a bot that answers flat, a plain DM")
        other = remote("visible")
        forums = [chat.get("channel") for chat in remote("bot-topics-state").get("forums", [])]
        check("other bot: plain DM (no topic strip; the forums are only the thread bots' DMs)", other.get("location") == 0 and channel in forums, json.dumps(forums))
    if a.human:
        open_dm(a.human)
        time.sleep(1.0)
        shot("09-human-dm.png", f"{a.human}: a human DM, unchanged")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", choices=["serve", "seed", "flat", "titles", "ios"])
    ap.add_argument("--udid")
    ap.add_argument("--axe")
    ap.add_argument("--out", default=".")
    ap.add_argument("--force", action="store_true", help="ios: force the bot's DM into forum mode (debug override)")
    ap.add_argument("--other-bot", default="agent-browser")
    ap.add_argument("--human", default="bob")
    ap.add_argument("--bot-token-file", required=True)
    ap.add_argument("--person-token-file")
    ap.add_argument("--person", default="carol")
    ap.add_argument("--base", default="http://127.0.0.1:8065")
    ap.add_argument("--serve-for", type=int, default=900)
    ap.add_argument("--progress-at", type=float, default=1.5)
    ap.add_argument("--answer-at", type=float, default=9.0)
    ap.add_argument("--no-titles", action="store_true")
    ap.add_argument("--message", default="Mac Status: all good")
    ap.add_argument("--prefix", default="")
    ap.add_argument("--log")
    a = ap.parse_args()
    if a.mode == "seed" and not a.person_token_file:
        ap.error("seed needs --person-token-file")
    if a.mode == "ios" and not (a.udid and a.axe):
        ap.error("ios needs --udid and --axe")
    {"serve": serve, "seed": seed, "flat": flat, "titles": titles, "ios": ios}[a.mode](a)


if __name__ == "__main__":
    main()
