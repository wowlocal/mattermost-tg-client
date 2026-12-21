"""Heat analysis: per-process CPU of one simulator's process tree (and host helpers naming its UDID) per phase.
usage: python3 analyze.py <run dir> <udid>"""
import collections, os, re, sys
d, udid = sys.argv[1], sys.argv[2]
ph = {}
for line in open(os.path.join(d, "phases.txt")):
    p = line.split()
    if len(p) == 2: ph[p[0]] = float(p[1])
samples = []  # (t, {pid: (ppid, secs, cmd)})
cur = None
def secs(s):
    m = re.match(r"(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+(?:\.\d+)?)$", s)
    if not m: return 0.0
    dd, hh, mm, ss = m.groups()
    return (int(dd or 0) * 86400) + int(hh or 0) * 3600 + int(mm) * 60 + float(ss)
for line in open(os.path.join(d, "ps.txt"), errors="replace"):
    if line.startswith("@"):
        if line.startswith("@end"): break
        cur = {}; samples.append((float(line.split()[1]), cur)); continue
    p = line.split(None, 3)
    if len(p) < 4: continue
    cur[int(p[0])] = (int(p[1]), secs(p[2]), p[3].strip())
def tree(snap):
    root = [pid for pid, (pp, s, c) in snap.items() if "launchd_sim" in c and udid in c]
    keep = set(root)
    changed = True
    while changed:
        changed = False
        for pid, (pp, s, c) in snap.items():
            if pid not in keep and pp in keep: keep.add(pid); changed = True
    for pid, (pp, s, c) in snap.items():
        if udid in c: keep.add(pid)
    return keep
def name(c):
    if not c.startswith("/"):
        return c.split()[0]
    m = re.search(r"/([^/]+?)(?=\s+-|\s+/|$)", c)
    return m.group(1) if m else os.path.basename(c.split()[0])
def window(t0, t1):
    a = min(samples, key=lambda x: abs(x[0] - t0)); b = min(samples, key=lambda x: abs(x[0] - t1))
    keep = tree(b[1]) | tree(a[1])
    out = collections.Counter(); tot = 0.0
    for pid in keep:
        if pid in b[1]:
            s1 = b[1][pid][1]; s0 = a[1][pid][1] if pid in a[1] and a[1][pid][2] == b[1][pid][2] else 0.0
            dv = max(0.0, s1 - s0); out[name(b[1][pid][2])] += dv; tot += dv
    return b[0] - a[0], out, tot
def series(proc, t0, t1):
    pts = [x for x in samples if t0 - 3 <= x[0] <= t1 + 3]
    res = []
    for (ta, sa), (tb, sb) in zip(pts, pts[1:]):
        va = sum(v[1] for pid, v in sa.items() if name(v[2]) == proc and pid in tree(sa))
        vb = sum(v[1] for pid, v in sb.items() if name(v[2]) == proc and pid in tree(sb))
        res.append(round(100 * max(0, vb - va) / (tb - ta)))
    return res
for label, t0, t1 in (("idle (60 s, before)", ph["base_start"], ph["task_start"]),
                      ("agent task (300 s)", ph["task_start"], ph["task_end"]),
                      ("after task (175 s)", ph["task_end"], ph["after_end"])):
    dur, out, tot = window(t0, t1)
    print("== %s: window %.0f s, sim tree total %.1f s CPU = %.1f %% of one core" % (label, dur, tot, 100 * tot / dur))
    for n, v in out.most_common(8):
        if v >= 0.05: print("   %-28s %7.2f s  %5.1f %%" % (n[:28], v, 100 * v / dur))
for proc in ("Telegram", "backboardd"):
    print("%s %% per 5 s over the task: %s" % (proc, series(proc, ph["task_start"], ph["task_end"])))
    print("%s %% per 5 s after: %s" % (proc, series(proc, ph["task_end"], ph["after_end"])))
