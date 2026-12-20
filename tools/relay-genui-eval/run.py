#!/usr/bin/env python3
"""The GenUI eval on the real dev bot (docs/relay-inline-widgets.md, "GenUI integration"): every case of cases.yaml
is posted to the `relaybrowser` dev bot's DM as a seed person (carol by default), each case in its own topic (a
top-level post: its own Hermes session), the bot's turn is read back from the profile's state.db (tool calls, the
bridged `tool_call`s unwrapped, results) and from the server (its posts, with widget props), and one JSON record per
case is written to <out>/records.jsonl. judge.py turns them into genui-principles cases and judges them.

    tools/relay-genui-eval/run.py --out ~/relay-builds/genui/eval/<run> [--only id,id] [--parallel 3]

A case is a list of turns: {say: text} posts text (the first turn opens the topic, later ones reply in it);
{tap: label-or-id} taps an option or a button of the bot's latest widget in the topic (as the phone does: a widget
query to the server plugin). Tokens are read from files and never printed: the dev bot's from the profile's .env
(only to find its user id), the person's from a login with the dev server's seed password.
"""
import argparse, concurrent.futures, json, os, re, sqlite3, sys, threading, time, urllib.error, urllib.request, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.environ.get("RELAY_EVAL_MM_URL", "http://127.0.0.1:8065")
PROFILE = os.path.expanduser(os.environ.get("RELAY_EVAL_PROFILE", "~/.hermes/profiles/relaybrowser"))
SEED_ENV = os.path.expanduser(os.environ.get(
    "RELAY_EVAL_SEED_ENV", "~/Developer/relay-calls-integration/ios-device/infra/dev-server/.env"))
PLUGIN = "/plugins/org.relaychat.browser"
_print = threading.Lock()


def log(*a):
    with _print:
        print(*a, flush=True)


def env_value(path, key):
    for line in open(path):
        if line.startswith(key + "="):
            return line.split("=", 1)[1].strip().strip('"').strip("'")
    return ""


def http(method, path, token, body=None, timeout=30):
    req = urllib.request.Request(SERVER + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else {}, r.headers
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw or b"{}"), e.headers
        except ValueError:
            return e.code, {"raw": raw[:200].decode("utf-8", "replace")}, e.headers


def login(person):
    password = env_value(SEED_ENV, "SEED_USER_PASSWORD")
    req = urllib.request.Request(SERVER + "/api/v4/users/login", method="POST",
                                 data=json.dumps({"login_id": person, "password": password}).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return r.headers.get("Token"), json.loads(r.read())


def db_rows(sql, args=()):
    con = sqlite3.connect(f"file:{os.path.join(PROFILE, 'state.db')}?mode=ro", uri=True, timeout=10)
    try:
        return con.execute(sql, args).fetchall()
    finally:
        con.close()


class Env:
    def __init__(self, person):
        self.person_token, me = login(person)
        self.person_id = me["id"]
        bot_token = env_value(os.path.join(PROFILE, ".env"), "MATTERMOST_TOKEN")
        _, bot, _ = http("GET", "/api/v4/users/me", bot_token)
        self.bot_id = bot["id"]
        self.bot_name = bot.get("username")
        _, ch, _ = http("POST", "/api/v4/channels/direct", self.person_token, [self.person_id, self.bot_id])
        self.channel = ch["id"]


def post(env, text, root=""):
    body = {"channel_id": env.channel, "message": text}
    if root:
        body["root_id"] = root
    status, p, _ = http("POST", "/api/v4/posts", env.person_token, body)
    if status != 201:
        raise RuntimeError(f"post failed: {status} {p}")
    return p


def thread_posts(env, root):
    _, t, _ = http("GET", f"/api/v4/posts/{root}/thread", env.person_token)
    posts = list((t.get("posts") or {}).values())
    return sorted(posts, key=lambda p: p["create_at"])


def user_row(post_id, limit=240):
    began = time.time()
    while time.time() - began < limit:
        rows = db_rows("select id, session_id from messages where platform_message_id = ? and role = 'user' "
                       "order by id desc limit 1", (post_id,))
        if rows:
            return rows[0]
        time.sleep(1.5)
    return None


def any_user_row_after(session, after_id):
    rows = db_rows("select id from messages where session_id = ? and id > ? and role = 'user' order by id limit 1",
                   (session, after_id))
    return rows[0][0] if rows else None


def wait_idle(session, after_id, quiet=12.0, limit=600.0):
    """Until the session's newest row is the assistant's final text and nothing changed for `quiet` seconds."""
    began, last_sig, last_change = time.time(), None, time.time()
    while time.time() - began < limit:
        rows = db_rows("select id, role, tool_calls, content from messages where session_id = ? and id > ? and role in "
                       "('user', 'assistant', 'tool') order by id", (session, after_id))
        sig = (len(rows), rows[-1][0] if rows else None)
        if sig != last_sig:
            last_sig, last_change = sig, time.time()
        final = rows and rows[-1][1] == "assistant" and not rows[-1][2]
        if final and time.time() - last_change > quiet:
            return rows[-1][0], False
        time.sleep(1.0)
    return (last_sig or (0, after_id))[1], True


def unwrap_calls(tool_calls_json):
    """[(name, args, call_id)]; a bridged tool_call becomes its underlying calls."""
    out = []
    try:
        calls = json.loads(tool_calls_json or "[]")
    except ValueError:
        return out
    for c in calls:
        fn = c.get("function") or {}
        name = fn.get("name", "")
        try:
            args = json.loads(fn.get("arguments") or "{}")
        except ValueError:
            args = {"_raw": fn.get("arguments")}
        cid = c.get("id") or c.get("call_id")
        if name == "tool_call" and isinstance(args.get("calls"), list):
            for sub in args["calls"]:
                out.append((sub.get("name", "?"), sub.get("arguments") or {}, cid, True))
        else:
            out.append((name, args, cid, False))
    return out


def turn_trace(session, from_id, to_id):
    rows = db_rows("select id, role, content, tool_calls, tool_call_id, tool_name from messages where session_id = ? "
                   "and id > ? and id <= ? order by id", (session, from_id, to_id))
    tools, results, texts = [], {}, []
    for rid, role, content, tool_calls, tool_call_id, tool_name in rows:
        if role == "assistant":
            for name, args, cid, bridged in unwrap_calls(tool_calls):
                tools.append({"name": name, "args": args, "call_id": cid, "bridged": bridged})
            if content and content.strip():
                texts.append(content.strip())
        elif role == "tool":
            results.setdefault(tool_call_id, []).append((content or "")[:6000])
    for t in tools:
        t["result"] = "\n".join(results.get(t["call_id"], []))[:6000]
    return tools, texts


def turn_posts(env, root, since_ms, tools, texts, seen):
    """The bot's posts of this turn: in the topic's thread, or flat in the DM (reply mode off) when a tool result
    names the post or the post is one of the turn's texts (so parallel cases do not take each other's posts)."""
    out = {p["id"]: p for p in thread_posts(env, root) if p["user_id"] == env.bot_id and p["id"] not in seen}
    named, captions = set(), set()
    for t in tools:
        named.update(re.findall(r'post_id"\s*:\s*"([a-z0-9]{26})"', t.get("result") or ""))  # confirm_post_id too
        # A card posted after the reply (a screen offer) is known by its caption in the tool's result.
        captions.update(re.findall(r'"caption"\s*:\s*"([^"]{6,})"', t.get("result") or ""))
    norm = lambda x: re.sub(r"\s+", " ", x or "").strip()
    wanted = {norm(x) for x in texts}
    _, chan, _ = http("GET", f"/api/v4/channels/{env.channel}/posts?since={since_ms}", env.person_token)
    for p in (chan.get("posts") or {}).values():
        if p["user_id"] != env.bot_id or p["id"] in seen or p["id"] in out:
            continue
        if p["id"] in named or (norm(p.get("message")) and norm(p.get("message")) in wanted) or \
                ((p.get("props") or {}).get("relay_widget") and norm(p.get("message")) in {norm(c) for c in captions}):
            out[p["id"]] = p
    return sorted(out.values(), key=lambda p: p["create_at"])


def widget_of(p):
    w = (p.get("props") or {}).get("relay_widget")
    if not isinstance(w, dict):
        return None
    return {"post_id": p["id"], "caption": p.get("message", ""), "html": w.get("html", ""),
            "public_data": w.get("public_data"), "allow_queries": w.get("allow_queries")}


def tap(env, widget_post_id, data):
    status, body, _ = http("POST", f"{PLUGIN}/v2/widget-queries?wait=0", env.person_token,
                           {"id": str(uuid.uuid4()), "post_id": widget_post_id, "data": data})
    return status, body


def resolve_tap(widget, wanted):
    """The tap data for `wanted` (an option's id or label, case-insensitive) on a widget: choice:<id> or act:<id>."""
    state = {}
    try:
        state = json.loads(widget.get("public_data") or "{}")
    except ValueError:
        pass
    wanted_l = wanted.lower()
    html = widget.get("html", "")
    m = re.search(r"var A=(\[.*?\]),AW=", html, flags=re.S)  # an action card's buttons: [{id, label}]
    if m:
        try:
            for a in json.loads(m.group(1)):
                if wanted_l in str(a.get("label", "")).lower() or wanted_l == str(a.get("id", "")).lower():
                    return "act:" + str(a["id"])
        except ValueError:
            pass
    # Options and buttons as the templates carry them: state "o" = [[id, label...]], "a" = action ids.
    for o in state.get("o") or []:
        if isinstance(o, list) and o and (str(o[0]).lower() == wanted_l or
                                          any(wanted_l in str(x).lower() for x in o[1:2])):
            return "choice:" + str(o[0])
    for m in re.finditer(r"request\(['\"]((?:choice|act):[A-Za-z0-9_-]+)['\"]\)[^<]*?>([^<]*)<", html):
        if wanted_l in m.group(2).lower() or m.group(1).split(":", 1)[1].lower() == wanted_l:
            return m.group(1)
    ids = [str(x) for x in state.get("a") or []] + [str(x) for x in state.get("acts") or []]
    for i in ids:
        if i.lower() == wanted_l or wanted_l in i.lower():
            return "act:" + i
    if wanted_l == "first":
        for o in state.get("o") or []:
            if isinstance(o, list) and o:
                return "choice:" + str(o[0])
        m = re.search(r"request\(['\"]((?:choice|act):[A-Za-z0-9_-]+)['\"]\)", html)
        if m:
            return m.group(1)
        if ids:
            return "act:" + ids[0]
    return None


def run_case(env, case, out_dir):
    for step in case.get("setup") or []:  # preconditions (offers.yaml): run in the person's chat as the bot
        SETUPS[step](env)
    record = {"id": case["id"], "type": case.get("type"), "expect": case.get("expect"), "lang": case.get("lang", "ru"),
              "offer": case.get("offer"), "group": case.get("group"), "turns": []}
    root, session, last_row = "", None, 0
    seen_posts = set()
    began = time.time()
    for i, turn in enumerate(case["turns"]):
        t0 = time.time()
        entry = {"i": i}
        widgets, data = [], None
        if "tap" in turn:
            # The cards this case's bot posted so far (flat in the DM or in the thread), freshest state from the server.
            seen_cards = [p["widget"]["post_id"] for e in record["turns"] for p in e.get("bot_posts", [])
                          if p.get("widget") and p["widget"].get("allow_queries")]
            widgets = []
            for pid in seen_cards:
                _, fresh, _ = http("GET", f"/api/v4/posts/{pid}", env.person_token)
                w = widget_of(fresh) if isinstance(fresh, dict) and fresh.get("id") else None
                if w:
                    widgets.append(w)
            # card: which of the case's cards to tap (default the newest; 0 = the first, e.g. a replaced one)
            target = widgets[int(turn.get("card", -1))] if widgets else None
            data = resolve_tap(target, str(turn["tap"])) if target else None
            if not data and turn.get("or_say"):
                entry["tap_fallback"] = f"no widget option to tap for {turn['tap']!r}: wrote instead"
                turn = {"say": turn["or_say"]}
        if turn.get("new_topic") and "say" in turn:
            root, last_row = "", 0  # a new topic: a new root, its own session
        if "say" in turn:
            if not root:
                # The topic's root: a typed post the gateway ignores (Mattermost adapter: posts with a type are
                # system posts), so each case's first message is a reply in it and opens its own session.
                status, rp, _ = http("POST", "/api/v4/posts", env.person_token,
                                     {"channel_id": env.channel, "message": "Новая тема", "type": "custom_genui_eval"})
                if status != 201:
                    raise RuntimeError(f"root post failed: {status} {rp}")
                root = rp["id"]
                seen_posts.add(root)
            p = post(env, turn["say"], root)
            entry.update({"user": turn["say"], "post_id": p["id"]})
            seen_posts.add(p["id"])
            row = user_row(p["id"])
            if not row:
                entry["error"] = "the bot never took the post"
                record["turns"].append(entry)
                break
            row_id, session = row
            since_id = row_id - 1
        else:
            if not data:
                entry.update({"user": f"[tap {turn['tap']}]", "error": "no widget option to tap"})
                record["turns"].append(entry)
                break
            status, body = tap(env, target["post_id"], data)
            entry.update({"user": f"[taps «{turn['tap']}» on the card: {data}]", "tap": data, "tap_status": status})
            began_wait = time.time()
            row_id = None
            tapped = target["post_id"]
            while time.time() - began_wait < float(turn.get("wait", 120)):  # a dead tap (closed card): no turn
                row_id = any_user_row_after(session, last_row)
                if row_id:
                    break
                # The gateway brings a tap to the chat's own session (not the topic's): find it by the card's post.
                rows = db_rows("select id, session_id from messages where role = 'user' and timestamp > ? and "
                               "content like ? order by id limit 1", (began_wait - 5, f'%post="{tapped}"%'))
                if rows:
                    row_id, tap_session = rows[0]
                    entry["tap_session"] = tap_session
                    break
                time.sleep(1.5)
            if not row_id:
                entry["note"] = "the tap woke no turn"
                record["turns"].append(entry)
                continue
            since_id = last_row
            got = db_rows("select content from messages where id = ?", (row_id,))
            entry["injected"] = (got[0][0] or "")[:1500] if got else ""
        turn_session = entry.get("tap_session") or session
        if entry.get("tap_session"):
            since_id = row_id - 1
        end_id, timed_out = wait_idle(turn_session, since_id)
        tools, texts = turn_trace(turn_session, row_id, end_id)
        time.sleep(2.0)  # the last post lands after the final row
        posts = turn_posts(env, root, int(t0 * 1000) - 2000, tools, texts, seen_posts)
        for p in posts:
            seen_posts.add(p["id"])
        entry.update({"session": turn_session, "tools": tools, "assistant_texts": texts,
                      "bot_posts": [{"id": p["id"], "message": p.get("message", ""), "widget": widget_of(p),
                                     "props_keys": sorted((p.get("props") or {}).keys())} for p in posts],
                      "seconds": round(time.time() - t0, 1), "timed_out": timed_out})
        record["turns"].append(entry)
        if not entry.get("tap_session"):
            last_row = end_id
    record["seconds"] = round(time.time() - began, 1)
    record["root"] = root
    record["started_ms"], record["ended_ms"] = int(began * 1000), int(time.time() * 1000)
    usage = db_rows("select input_tokens, output_tokens, cache_read_tokens, estimated_cost_usd, model from sessions "
                    "where id = ?", (session,)) if session else []
    if usage:
        record["usage"] = dict(zip(("input", "output", "cache_read", "cost_usd", "model"), usage[0]))
    log(f"  {case['id']}: {record['seconds']} s, tools: " +
        ", ".join(t["name"] for e in record["turns"] for t in e.get("tools", [])))
    return record


def _bot_tools(env):
    """The plugin's own tools aimed at this person's chat (setups only), in a scratch Hermes home."""
    import tempfile
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(HERE)), "tools", "hermes-relay-browser"))
    os.environ.update({"RELAY_BROWSER_MM_URL": SERVER, "RELAY_BROWSER_MM_TOKEN": env_value(os.path.join(PROFILE, ".env"),
                                                                                             "MATTERMOST_TOKEN"),
                       "RELAY_BROWSER_USER_ID": env.person_id, "RELAY_BROWSER_CHANNEL_ID": env.channel,
                       "HERMES_HOME": tempfile.mkdtemp(prefix="relay-eval-setup-")})
    from relay_browser import hub
    return hub


def _setup_hub_cny(env):
    hub = _bot_tools(env)
    print("  setup:", hub.relay_hub_post({"slug": "cny-rub", "title": "Юань · ЦБ", "template": "stat",
                                          "fields": {"value": "12,10", "unit": "₽", "caption": "ЦБ РФ"},
                                          "expires_in": 7200})[:120], flush=True)


SETUPS = {"hub_cny": _setup_hub_cny}


def load_cases(path):
    import yaml
    return yaml.safe_load(open(path))["cases"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--cases", default=os.path.join(HERE, "cases.yaml"))
    ap.add_argument("--only", default="")
    ap.add_argument("--person", default="carol")
    ap.add_argument("--parallel", type=int, default=3)
    ap.add_argument("--label", default="")
    a = ap.parse_args()
    out = os.path.expanduser(a.out)
    os.makedirs(out, exist_ok=True)
    cases = load_cases(a.cases)
    if a.only:
        wanted = set(a.only.split(","))
        cases = [c for c in cases if c["id"] in wanted]
    done = set()
    rec_path = os.path.join(out, "records.jsonl")
    if os.path.exists(rec_path):
        done = {json.loads(l)["id"] for l in open(rec_path) if l.strip()}
    cases = [c for c in cases if c["id"] not in done]
    env = Env(a.person)
    meta = {"label": a.label, "started": time.strftime("%Y-%m-%d %H:%M:%S"), "person": a.person, "bot": env.bot_name,
            "plugin_version": open(os.path.join(PROFILE, "plugins/relay_browser/plugin.yaml")).read().split("version:")[1].split()[0]}
    json.dump(meta, open(os.path.join(out, "meta.json"), "w"), indent=1)
    log(f"{len(cases)} cases -> {out} (plugin {meta['plugin_version']})")
    lock = threading.Lock()

    def one(c):
        try:
            r = run_case(env, c, out)
        except Exception as e:  # one case's failure never stops the run
            r = {"id": c["id"], "type": c.get("type"), "error": f"{type(e).__name__}: {e}"}
            log(f"  {c['id']}: ERROR {r['error']}")
        with lock:
            with open(rec_path, "a") as f:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")

    with concurrent.futures.ThreadPoolExecutor(max_workers=a.parallel) as pool:
        list(pool.map(one, cases))


if __name__ == "__main__":
    main()
