#!/usr/bin/env python3
"""Replays an agent's progress post (docs/relay-agent-progress.md) into a Mattermost DM as the bot, without a model:
the post is created and patched the way the Hermes plugin does it (Hermes' own text while running, the light props on
each edit, the full props and the summary as the last patch), so a client's rendering can be checked step by step.

    RELAY_BROWSER_MM_URL=http://127.0.0.1:8065 RELAY_BROWSER_MM_TOKEN=<bot token> \\
    tools/relay_agent_progress_replay.py --channel <DM id> --from <thread.json or posts.json> [--post <id>] \\
        [--every 2.5] [--hold 0] [--stop-after N] [--root <post id>]

--from takes a file saved from a real turn (GET /posts/<root>/thread or /channels/<id>/posts): the progress post
(--post, else the newest one with props.relay_progress) is the script. --stop-after N leaves the post running after N
steps (for screenshots of a running line); --hold waits before the last patch.
"""
import argparse, json, os, sys, time, urllib.request


def api(base, token, method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base.rstrip("/") + "/api/v4/" + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--channel", required=True)
    p.add_argument("--from", dest="source", required=True)
    p.add_argument("--post")
    p.add_argument("--root", default="")
    p.add_argument("--every", type=float, default=2.5)
    p.add_argument("--hold", type=float, default=0.0)
    p.add_argument("--stop-after", type=int, default=0)
    a = p.parse_args()
    base, token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
    posts = json.load(open(a.source))["posts"]
    candidates = [q for q in posts.values() if (q.get("props") or {}).get("relay_progress") and not q.get("delete_at")]
    if a.post:
        candidates = [posts[a.post]]
    final = max(candidates, key=lambda q: q.get("update_at", 0))["props"]["relay_progress"]
    steps = final["steps"]
    now = int(time.time() * 1000)
    started = now
    t0 = steps[0].get("t", 0) if steps else 0

    def light(upto, state="running"):
        shown = [{k: v for k, v in s.items() if k != "detail"} for s in steps[:upto]]
        heads = [s for s in shown if not s.get("quiet")] or shown
        value = {"v": 1, "id": final.get("id", "replay"), "seg": 1, "state": state, "lang": final.get("lang", "en"),
                 "after": "collapse", "started": started, "updated": int(time.time() * 1000), "steps": shown}
        if heads:
            value["current"] = {"icon": heads[-1].get("icon", "⚙️"), "text": heads[-1].get("text", "")}
        return value

    def hermes_text(upto):
        return "\n".join(f"{s.get('icon', '⚙️')} {(s.get('detail') or '').split(':')[0] or 'tool'}..." for s in steps[:upto])

    body = {"channel_id": a.channel, "message": hermes_text(1), "root_id": a.root,
            "props": {"disable_mentions": True, "relay_progress": light(1)}}
    post = api(base, token, "POST", "posts", body)
    pid = post["id"]
    print("post", pid, flush=True)
    last = len(steps) if not a.stop_after else min(a.stop_after, len(steps))
    for i in range(2, last + 1):
        time.sleep(a.every)
        api(base, token, "PUT", f"posts/{pid}/patch", {"message": hermes_text(i),
                                                         "props": {"disable_mentions": True, "relay_progress": light(i)}})
        print(f"step {i}/{len(steps)}: {steps[i - 1].get('text')}", flush=True)
    if a.stop_after:
        return
    time.sleep(a.hold)
    full = dict(final)
    full["started"] = started
    full["finished"] = int(time.time() * 1000)
    full["updated"] = full["finished"]
    full["summary"] = final.get("summary")
    api(base, token, "PUT", f"posts/{pid}/patch", {"message": final.get("summary") or "done",
                                                     "props": {"disable_mentions": True, "relay_progress": full}})
    print("done:", final.get("summary"), flush=True)


if __name__ == "__main__":
    sys.exit(main())
