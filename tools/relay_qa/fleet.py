"""`qa.py queue`: one queue over several lanes (lanes.py decides, health.py judges the lanes).

One process per lane, because a scenario runs in the runner's process (its `time.sleep` is hooked). The parent hands out
one scenario at a time over a pipe. The lanes boot one after another, each when the device host is calm.
"""
import glob
import json
import multiprocessing
import os
import signal
import sys
import time
import traceback
from multiprocessing.connection import wait

import lanes

CHECK_EVERY = 10        # scenarios between two health checks of a lane without a failure


def check_after(lane, result):
    """Keep the completed attempt even if recovery of the device itself fails."""
    import health
    try:
        problems, found = health.check(lane.d, lane.dc, lane.name)
    except Exception as e:
        problems, found = ["health check failed (%s)" % type(e).__name__], []
    if result["status"] != "pass" and (found or problems):
        result["lane_problems"] = found or problems
    return problems


def worker(pipe, variant, run_id, run_dir, scenario_ids):
    """A lane: opens it, checks it, then answers ("result", result, problems) to every ("run", id) until ("stop",)."""
    import health
    import qa
    out = open(os.path.join(run_dir, "lane-%s.log" % variant["device"]), "a", buffering=1)
    sys.stdout = sys.stderr = out
    lane = None

    def leave(signum, frame):
        if lane is not None:
            lane.close()
        os._exit(128 + signum)
    signal.signal(signal.SIGTERM, leave)
    signal.signal(signal.SIGINT, signal.SIG_IGN)       # ^C goes to the parent, which stops the lanes
    try:
        mods = {m["id"]: (mod, m) for mod, m in qa.select(scenario_ids, "")}
        lane = qa.Lane(variant, run_id, run_dir)
        lane.open()
        problems, found = health.check(lane.d, lane.dc, lane.name)
        pipe.send(("ready", {"commit": lane.inst["commit"], "sha256": lane.inst["sha256"], "found": found}, problems))
        since = 0
        while True:
            msg = pipe.recv()
            if msg[0] == "stop":
                break
            print("  " + msg[1])
            r = lane.run(*mods[msg[1]], retry=msg[2])
            print("  -> " + qa.say(r))
            since += 1
            problems = []
            if r["status"] != "pass" or since >= CHECK_EVERY:
                since = 0
                problems = check_after(lane, r)
            pipe.send(("result", r, problems))
    except (EOFError, KeyboardInterrupt):
        pass
    except BaseException as e:  # noqa: BLE001 - the parent has to hear about it whatever it was
        traceback.print_exc()
        try:
            pipe.send(("gone", "%s: %s" % (type(e).__name__, str(e)[:200]), []))
        except OSError:
            pass
    finally:
        if lane is not None:
            lane.close()


def history(runs_dir):
    out = []
    for f in sorted(glob.glob(os.path.join(runs_dir, "*", "results.json"))):
        try:
            with open(f) as fh:
                out.append(json.load(fh).get("scenarios", []))
        except (OSError, ValueError):
            pass
    return lanes.durations(out)


def run_queue(queue, names, start, log, on_result=lambda r: None, same_build=True):
    """Drives the lanes until nothing is left. `start(name)` -> (pipe, process). Lanes open one at a time."""
    pipes, procs, idle, opening, build = {}, {}, set(), None, None
    todo = list(names)
    ended = False

    def out(name, why):
        log("LANE OUT %s: %s" % (name, why))
        queue.lane_out(name, why)
        idle.discard(name)

    try:
        while True:
            if not queue.left():
                ended = True
                break                           # a lane may still be waiting for the host: it is not needed
            if opening is None and todo:
                opening = todo.pop(0)
                pipes[opening], procs[opening] = start(opening)
            for name in sorted(idle):
                job = queue.take(name)
                if job:
                    idle.discard(name)
                    pipes[name].send(("run", job.id, bool(job.attempts or job.lost)))
            live = {n: p for n, p in pipes.items() if n not in queue.out}
            busy = [n for n in live if n not in idle]
            if not busy:
                if todo:
                    continue
                ended = True
                break                           # what is left, no living lane can take
            for pipe in wait([live[n] for n in busy], timeout=60):
                name = next(n for n in busy if live[n] is pipe)
                try:
                    kind, what, problems = pipe.recv()
                except (EOFError, OSError):
                    kind, what, problems = "gone", "its process died", []
                if name == opening:
                    opening = None
                if kind == "gone":
                    out(name, what)
                    continue
                if kind == "ready":
                    build = build or what["sha256"]
                    log("lane %s is up (commit %s)%s" % (name, what["commit"][:10],
                                                         "; put right: " + "; ".join(what["found"]) if what["found"] else ""))
                    if same_build and what["sha256"] != build:
                        problems = ["it holds another build (%s)" % what["commit"][:10]]
                else:
                    job = next(j for j in queue.jobs if j.running == name)
                    queue.done(job, what)
                    on_result(what)
                    log("%-14s %s %s (%.0f s, %d left)" % (name, what["status"].upper(), job.id, what["duration"],
                                                          len(queue.left())))
                if problems:
                    out(name, "; ".join(problems))
                    try:
                        pipe.send(("stop",))
                    except OSError:
                        pass
                else:
                    idle.add(name)
    finally:
        for name, pipe in pipes.items():
            try:
                pipe.send(("stop",))
            except (OSError, ValueError):
                pass
        for name, proc in procs.items():
            proc.join(300 if ended and name in idle else 20)      # its last pictures may still be on their way
            if proc.is_alive():
                proc.terminate()                # it releases its lease
                proc.join(20)


def cmd_queue(args):
    import qa
    chosen = qa.select(args.scenarios, args.suite)
    chosen = [m for _, m in chosen if "ios" in m["platforms"]]
    names = [n.strip() for n in args.lanes.split(",") if n.strip()]
    variants = {n: {"device": n, "appearance": args.appearance, "lang": args.lang, "telegram_lang": args.telegram_lang}
                for n in names}
    facts = [qa.Lane(v, "plan", "").facts() for v in variants.values()]
    for key in ("udid", "person"):
        seen = [f[key] for f in facts if f[key]]
        if len(seen) != len(set(seen)):
            sys.exit("two lanes share one %s: their scenarios would change each other's state" % key)
    seconds = history(os.path.expanduser(os.environ.get("RELAY_QA_HISTORY", "~/relay-builds/qa/runs")))
    queue = lanes.Queue(chosen, facts, seconds, ipad_all=args.ipad == "all")
    if not queue.jobs:
        sys.exit("no scenarios for these lanes")
    total = {k: sum(j.seconds for j in queue.jobs if j.kind == k) for k in ("phone", "ipad")}
    count = {k: sum(f["kind"] == k for f in facts) for k in total}
    print("%d jobs: phone %d (%.1f estimated device-hours, %d lane(s)), iPad %d (%.1f, %d)" % (
        len(queue.jobs), sum(j.kind == "phone" for j in queue.jobs), total["phone"] / 3600, count["phone"],
        sum(j.kind == "ipad" for j in queue.jobs), total["ipad"] / 3600, count["ipad"]))
    if queue.left_out:
        print("%d not for an iPad's layout, left to the phones (--ipad all runs them)" % len(queue.left_out))
    for i, why in queue.unplaced:
        print("NOT RUN  %s: %s" % (i, why))
    if args.plan:
        for j in sorted(queue.jobs, key=lambda j: -j.seconds):
            print("  %5.0f s  %-6s %s" % (j.seconds, j.kind, j.id))
        return 0
    run_id, run_dir = qa.new_run(args.label)
    began, results = time.time(), []
    ctx = multiprocessing.get_context("spawn")
    log_file = open(os.path.join(run_dir, "queue.log"), "a", buffering=1)

    def log(line):
        line = "%s %s" % (time.strftime("%H:%M:%S"), line)
        print(line, flush=True)
        log_file.write(line + "\n")

    def start(name):
        here, there = ctx.Pipe()
        kind = next(f["kind"] for f in facts if f["name"] == name)
        ids = sorted({j.id for j in queue.jobs if j.kind == kind})
        p = ctx.Process(target=worker, args=(there, variants[name], run_id, run_dir, ids), name=name)
        p.start()
        there.close()
        return here, p

    def on_result(r):
        results.append(r)
        qa.keep(run_dir, r)

    def stop(signum, frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    try:
        run_queue(queue, names, start, log, on_result)
    except KeyboardInterrupt:
        log("stopped by hand")
    qa.check_pictures(results)
    verdicts = queue.verdicts()
    qa.write_results(run_id, run_dir, results, suite=args.suite if not args.scenarios else "explicit", matrix="queue",
                     env=qa.load_config().get("env", {}), lanes=names, lanes_out=queue.out, verdicts=verdicts,
                     wall_seconds=round(time.time() - began))
    text = lanes.summary(verdicts) + "".join("\nLANE OUT %s: %s" % x for x in queue.out.items())
    with open(os.path.join(run_dir, "report.txt"), "w") as f:
        f.write(text + "\n")
    print(text)
    print("%.0f min on %d lane(s); %s" % ((time.time() - began) / 60, len(names), run_dir))
    return 0 if lanes.all_clean(verdicts) else 1
