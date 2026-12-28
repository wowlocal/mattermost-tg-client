"""Which lane runs what (`qa.py queue`), and what the results mean. No device access here: tests/test_lanes.py.

A lane is a dict: name, kind ("phone" | "ipad"), udid, size, person, lang, net (its account is behind the network
conditioner). A job is one scenario on one kind of device: the phone lanes share the phone jobs, the iPad lanes the
iPad ones.

A failed job runs once more, on ANOTHER lane when one can take it. Both results stay in the report and in the evidence:
fail then pass is FLAKY, never a pass (the gate also refuses it: the first lane's newest result is still a failure).
"""
import re
import statistics

DEFAULT_SECONDS = 90.0
MAX_ATTEMPTS = 2          # results a scenario may produce
MAX_LOST = 2              # times a lane may die under it without a result


def lane_kind(dc):
    return "ipad" if dc.get("size") == "ipad" else "phone"


def for_ipad(meta):
    """Depends on the iPad's layout (split view, form sheets, bars at the top, widget sizes), so the iPad runs it by
    default. Everything else runs there only with --ipad all."""
    return "ipad" in meta.get("tags", []) or "ipad" in (meta.get("run_on") or {}).get("size", [])


def unfit(meta, lane):
    """Why the scenario cannot run on the lane at all, or None."""
    if lane.get("platform", "ios") not in meta.get("platforms", ["ios"]):
        return "platform"
    run_on = meta.get("run_on") or {}
    for key, value in (("size", lane.get("size")), ("device", lane["name"]), ("lang", lane.get("lang")),
                       ("person", lane.get("person"))):
        if key in run_on and value not in run_on[key]:
            return "run_on %s %s" % (key, run_on[key])
    if "net" in meta.get("needs", []) and not lane.get("net"):
        return "needs a lane with a net_port"
    return None


class Job:
    def __init__(self, meta, kind, seconds):
        self.meta, self.kind, self.seconds = meta, kind, seconds
        self.id = meta["id"]
        self.attempts = []        # results, in order: {"lane", "status", "error", "duration", ...}
        self.lost = []            # (lane, why): the lane died under it, no result
        self.running = None

    def failed(self):
        return bool(self.attempts) and self.attempts[-1]["status"] != "pass"

    def finished(self):
        return bool(self.attempts) and (not self.failed() or len(self.attempts) >= MAX_ATTEMPTS)


class Queue:
    def __init__(self, metas, lanes, seconds=None, ipad_all=False):
        self.lanes = {l["name"]: l for l in lanes}
        self.out = {}             # lane -> why it was taken out
        self.jobs, self.unplaced = [], []
        self.left_out = []        # not for the iPad, and no phone lane in this run: meant so, not a gap to report
        kinds = sorted({l["kind"] for l in lanes})
        for meta in metas:
            placed = False
            for kind in kinds:
                if kind == "ipad" and not (ipad_all or for_ipad(meta)):
                    continue
                fits = [l for l in lanes if l["kind"] == kind and not unfit(meta, l)]
                if fits:
                    placed = True
                    timing = meta.get("timing_id", meta["id"])
                    known = (seconds or {}).get("%s|%s" % (timing, kind))
                    self.jobs.append(Job(meta, kind, known or meta.get("estimate_seconds", DEFAULT_SECONDS)))
            if not placed and any(not unfit(meta, l) for l in lanes):
                self.left_out.append(meta["id"])
            elif not placed:
                why = sorted({unfit(meta, l) for l in lanes})
                self.unplaced.append((meta["id"], "; ".join(why)))

    def fits(self, job):
        """The live lanes for the job. `wants` (a part only some lanes can cover) holds while one of those lives."""
        live = [l for n, l in self.lanes.items() if n not in self.out and l["kind"] == job.kind
                and not unfit(job.meta, l)]
        if "net" in job.meta.get("wants", []):
            live = [l for l in live if l.get("net")] or live
        return [l["name"] for l in live]

    def may(self, job, lane):
        if job.running or job.finished() or len(job.lost) >= MAX_LOST:
            return False
        fits = self.fits(job)
        if lane not in fits:
            return False
        been = {a["lane"] for a in job.attempts}
        return lane not in been or not [n for n in fits if n not in been]

    def take(self, lane):
        """The next job for an idle lane, or None. First what the fewest lanes can do (nobody else would take it off this
        one at the end), then the longest."""
        jobs = [j for j in self.jobs if self.may(j, lane)]
        if not jobs:
            return None
        job = min(jobs, key=lambda j: (len(self.fits(j)), -j.seconds, j.id))
        job.running = lane
        return job

    def done(self, job, result):
        result["retried"] = bool(job.attempts)
        # A late picture failure is attached to the same attempt before verdicts are computed.
        result["lane"] = job.running
        job.attempts.append(result)
        job.running = None

    def lane_out(self, lane, why):
        """The lane is not used any more. Its job, if any, gave no result and goes back to the queue."""
        self.out[lane] = why
        for job in self.jobs:
            if job.running == lane:
                job.running = None
                job.lost.append((lane, why))

    def left(self):
        return [j for j in self.jobs if not j.finished()]

    def verdicts(self):
        out = [verdict(j) for j in self.jobs]
        return out + [{"id": i, "kind": "-", "verdict": "not-run", "why": why, "attempts": []} for i, why in self.unplaced]


def uncovered(results):
    """Parts of a scenario its lanes could not run ({part: why}) and that no passing result of it covers."""
    missing = {}
    for r in results:
        missing.update(r.get("not_covered") or {})
    for r in results:
        if r["status"] == "pass":
            for part in r.get("covered") or []:
                missing.pop(part, None)
    return missing


def verdict(job):
    a = job.attempts
    states = {r["status"] == "pass" for r in a}
    missing = uncovered(a)
    if not a:
        v, why = "not-run", "; ".join("%s: %s" % x for x in job.lost) or "no lane was left for it"
    elif all(r["status"] == "not-run" for r in a):
        v, why = "not-run", "; ".join("%s: %s" % (r["lane"], first(r.get("error"))) for r in a)
    elif states == {True}:
        v = "partial" if missing else "pass"
        why = "; ".join("not covered: %s (%s)" % x for x in sorted(missing.items()))
    else:
        v = "flaky" if True in states else "fail"
        why = "; ".join("%s %s%s" % (r["lane"], r["status"].upper(), ": " + first(r.get("error")) if r.get("error") else "")
                        for r in a)
        if v == "fail" and len(a) == 1:
            why += " (no second result)"
    return {"id": job.id, "kind": job.kind, "verdict": v, "why": why, "not_covered": missing,
            "warnings": sorted({w for r in a for w in r.get("warnings") or []}),
            "attempts": [{k: r.get(k) for k in ("lane", "status", "error", "duration", "lane_problems")} for r in a]}


def first(error):
    return (error or "").split("\n")[0][:160]


def summary(verdicts):
    """The report's text: the counts, then everything that is not a clean pass."""
    order = ("fail", "flaky", "not-run", "partial")
    count = {v: sum(x["verdict"] == v for x in verdicts) for v in ("pass",) + order}
    lines = ["%(pass)d passed, %(fail)d failed, %(flaky)d flaky, %(partial)d passed with a part not covered, "
             "%(not-run)d not run" % count]
    for v in order:
        for x in verdicts:
            if x["verdict"] == v:
                lines.append("%-8s %s (%s): %s" % (v.upper(), x["id"], x["kind"], x["why"]))
    warned = {}                   # one line per warning (its numbers aside), with everything it was seen in
    for x in verdicts:
        for w in x.get("warnings") or []:
            warned.setdefault(re.sub(r"\d+", "#", w), []).append((w, "%s (%s)" % (x["id"], x["kind"])))
    for seen in warned.values():
        lines.append("WARNING  %d ×: %s — in %s" % (len(seen), seen[0][0], ", ".join(i for _, i in seen)))
    return "\n".join(lines)


def all_clean(verdicts):
    return bool(verdicts) and all(x["verdict"] == "pass" for x in verdicts)


def durations(runs):
    """Median seconds of the passing results, per "scenario|kind", from the scenarios of earlier results.json files."""
    seen = {}
    for scenarios in runs:
        for s in scenarios:
            dev = s.get("device") or {}
            if s.get("status") == "pass" and s.get("duration") and s.get("device_kind") != "emulator":
                kind = "ipad" if "iPad" in (dev.get("model") or "") or "ipad" in (dev.get("name") or "") else "phone"
                timing = s.get("timing_id", s["id"])
                seen.setdefault("%s|%s" % (timing, kind), []).append(s["duration"])
    return {k: statistics.median(v[-8:]) for k, v in seen.items()}


# --- the host -------------------------------------------------------------------------------------------------------

# Swap in use says little by itself: macOS leaves idle pages there (2026-12-27: 17 of 18 GB used with 76 % of memory free
# and no page moving). What hurts is swapping now (`swapout`, MB/s) and swap that grows under the run (`swap_growth`,
# GB); `start_swap` (GB in use) only keeps a run off a host that is already deep in it.
LIMITS = {"start_load": 10.0, "load": 24.0, "start_free": 20, "free": 10, "sims": 0,
          "start_swap": 20.0, "swap_growth": 4.0, "start_swapout": 5.0, "swapout": 25.0}


def host_busy(host, limits, starting, udid=None, swap_before=None):
    """Why the device host must not get more work now, or None. `starting`: a run or a boot, the stricter limits (an own
    lane's load does not stop the lanes that are already up). `sims` counts every
    booted simulator but the lane's own, `udid`. `swap_before`: GB of
    swap in use when the run began."""
    load, free = host.get("load"), host.get("free")
    top, low = (limits["start_load"], limits["start_free"]) if starting else (limits["load"], limits["free"])
    if load is None or free is None:
        return "the host does not tell its load and free memory"
    if load >= top:
        return "load %.0f (under %.0f wanted)" % (load, top)
    if free < low:
        return "%d %% of memory free (%d %% wanted)" % (free, low)
    swap, out = host.get("swap"), host.get("swapout")
    if swap is None or out is None:
        return "the host does not tell its swap"
    fast = limits["start_swapout"] if starting else limits["swapout"]
    if out >= fast:
        return "swapping out %.0f MB/s (under %.0f wanted)" % (out, fast)
    if starting and swap >= limits["start_swap"]:
        return "%.0f GB of swap in use (under %.0f wanted)" % (swap, limits["start_swap"])
    if swap_before is not None and swap - swap_before >= limits["swap_growth"]:
        return "swap grew by %.1f GB since the run began" % (swap - swap_before)
    others = [u for u in host.get("booted", []) if u != udid]
    if starting and limits.get("sims") and len(others) >= limits["sims"]:
        return "%d simulator(s) already booted (%d allowed)" % (len(others), limits["sims"])
    return None


# --- the lane's health ----------------------------------------------------------------------------------------------

# iOS's own questions, by their buttons. The check runs on Relay's chat list just after a launch: nothing asks there.
PROMPT_BUTTONS = {"запретить", "не разрешать", "don’t allow", "don't allow", "разрешить", "allow", "allow once",
                  "разрешить один раз", "при использовании приложения", "allow while using app"}
# Questions the location scenarios answer themselves, always so: (part of the text, the button).
KNOWN_PROMPTS = [("разрешить виджетам", "Разрешить"), ("allow widgets", "Allow")]


def os_prompt(labels):
    """None, or (what is asked, the button to press or None when a person has to decide)."""
    low = [l.strip().lower() for l in labels]
    if len(PROMPT_BUTTONS & set(low)) < 2:
        return None
    text = " ".join(low)
    for part, button in KNOWN_PROMPTS:
        if part in text and button.lower() in low:
            return part, button
    return " / ".join(l for l in labels if l.strip().lower() in PROMPT_BUTTONS), None
