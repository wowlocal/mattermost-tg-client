"""Heat check driver (selftest 2026-12-21): the dev bot relaybrowser drives the lane person's on-phone agent browser
through the plugin's /v2/commands (seed.py agent_command, the bot's token stays on the mini) for DURATION seconds:
open a fixture page, snapshot, scroll, screenshot, extract; ~4 s 'thinking' gap between commands, like a model turn.
usage: python3 drive_task.py <lane> <duration_s> <log.jsonl> [probe]"""
import json, os, sys, time
QA = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
sys.path.insert(0, QA)
import seed
cfg = json.load(open(os.path.join(QA, "devices.json")))
lane, duration, logp = sys.argv[1], float(sys.argv[2]), sys.argv[3]
s = seed.Seeder(lane, cfg["devices"][lane])
TASK, TITLE = "selftest-heat", "Heat check"
PAGES = ["dns", "github", "long", "dhl", "roveband"]
STEPS = [("open", None), ("snapshot", {}), ("scroll", {"direction": "down"}), ("screenshot", {}),
         ("scroll", {"direction": "bottom"}), ("extract", {}), ("scroll", {"direction": "top"}), ("snapshot", {})]
log = open(logp, "a")
def cmd(action, args=None, url=None):
    t = time.time()
    try:
        c = s.op("agent_command", action=action, url=url, args=args, task=TASK, title=TITLE, timeout_ms=60000)
        r = s.op("agent_result", id=c["id"], wait=60)
        res = r.get("result")
        ok = r.get("state") == "done" and not r.get("error")
        rec = {"t": round(t, 2), "action": action, "url": url, "state": r.get("state"), "ok": ok,
               "error": (r.get("error") or (res or {}).get("error") if isinstance(res, dict) else r.get("error")),
               "ms": int((time.time() - t) * 1000)}
    except Exception as e:  # noqa
        rec = {"t": round(t, 2), "action": action, "url": url, "exc": str(e)[:300], "ms": int((time.time() - t) * 1000)}
    log.write(json.dumps(rec) + "\n"); log.flush()
    print(json.dumps(rec), flush=True)
    return rec
start = time.time(); i = 0
if len(sys.argv) > 4:
    cmd("open", url="http://127.0.0.1:8895/dns.html"); cmd("snapshot", {}); cmd("extract", {}); cmd("screenshot", {})
    sys.exit(0)
while time.time() - start < duration:
    page = PAGES[(i // len(STEPS)) % len(PAGES)]
    action, args = STEPS[i % len(STEPS)]
    if action == "open":
        cmd("open", url="http://127.0.0.1:8895/%s.html" % page)
    else:
        cmd(action, args)
    i += 1
    time.sleep(4.0)
print("commands: %d in %.0f s" % (i, time.time() - start))
